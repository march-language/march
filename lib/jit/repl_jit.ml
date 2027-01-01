[@@@warning "-69"]
(* lib/jit/repl_jit.ml
 *
 * REPL JIT compilation engine.
 *
 * ROOT CAUSE FIX (2026-03): The original `partition_fns` function eagerly
 * recorded every "new" function in `compiled_fns` BEFORE calling
 * `compile_fragment`.  If clang or dlopen failed for any reason, the
 * functions were "poisoned" — marked as compiled but not present in any
 * loaded .so.  On the next REPL expression those functions were treated as
 * extern (declared but not defined), causing "undefined symbol" errors that
 * were hard to diagnose and persisted for the entire session.
 *
 * The fix separates classification from recording:
 *   • `partition_fns`     — pure classification, no side effects on compiled_fns
 *   • `mark_compiled_fns` — called ONLY after compile_fragment + dlopen succeed
 *
 * This ensures that if compilation fails, compiled_fns stays consistent with
 * the set of functions actually available in loaded .sos.  On the next REPL
 * expression the same functions are re-classified as "new" and re-emitted,
 * giving the user a clean retry rather than a cryptic undefined-symbol cascade.
 *)

(* Detect macOS without forking a subprocess — check for a macOS-only path. *)
let is_macos () =
  Sys.os_type = "Unix" &&
  Sys.file_exists "/System/Library/CoreServices/SystemVersion.plist"

type t = {
  runtime_so   : string;
  clang        : string;
  tmp_dir      : string;
  undef_flag   : string;  (* "-undefined dynamic_lookup" on macOS, "" elsewhere *)
  rt_link      : string;  (* macOS: " <runtime.so>" to bind runtime symbols
                             two-level (see compile_fragment_clang); "" on Linux,
                             where flat-namespace resolution is not a problem. *)
  mutable counter : int;
  (* Persistent variable slots: (bare_name, slot_idx, tir_ty).
     Each REPL variable is assigned a unique slot index; its value is stored in
     the C-level march_repl_slots[] table and retrieved via @march_repl_get.
     This replaces the old LLVM external-global bridge mechanism and eliminates
     cross-.so tagged-integer leaks. *)
  mutable var_slots : (string * int * March_tir.Tir.ty) list;
  mutable next_slot : int;
  mutable handles : Jit.dl_handle list;      (* open dl handles *)
  (* Per fragment with atoms: the function that takes its name table out of
     the runtime's registry ([compile_fragment]). *)
  mutable atom_drops : nativeint list;
  compiled_fns : (string, unit) Hashtbl.t;  (* fns already compiled in prior fragments *)
  (* Imports typed at the prompt (`use Foo.{f}`, `use Foo.*`): short name ->
     qualified fn, seeded into each later fragment's lowering
     ([Lower_state.repl_use_seed]); see [register_use]. *)
  use_aliases : (string, string) Hashtbl.t;
  (* Generic fns declared at the prompt, oldest first: a declaration alone
     instantiates nothing, so there is no body to compile.  Each later
     fragment carries them ([with_poly_decls]) and its lowering instantiates
     them at the types that fragment uses; an instance compiled before is
     reused by name ([partition_fns]). *)
  mutable poly_decls : (string * March_ast.Ast.decl) list;
  (* `$clo_wrap` trampolines DEFINED by a prior fragment of this session that
     ACTUALLY COMPILED.  Sibling of [compiled_fns] in every respect, including
     its commit discipline (see [commit_wraps]): every fragment of one session
     is materialized into a single symbol namespace, so a symbol emitted twice
     is a duplicate definition.  Codegen's own [emitted_wraps] table is
     per-FRAGMENT and cannot see across that boundary, so a second fragment
     using the same top-level fn as a first-class value re-defined
     `@<fn>$clo_wrap` — ORC's shared JITDylib rejects that outright
     ("duplicate definition of symbol"), while clang's per-.so flat namespace
     happened to tolerate it.  Reached by the emitters through
     [~session_wraps]: the first fragment to need a wrapper defines it, later
     ones emit a `declare`.  Lives on [t] (never global) because a NEW session
     gets a new dylib namespace in which none of these symbols exist. *)
  wrap_defined : (string, unit) Hashtbl.t;
  (* bind_name -> Digest of the declaration's marshaled AST, recorded when a
     REPL-typed `fn` compiles successfully (run_decl ~is_fn_decl:true only —
     stdlib-prelude and :load fns are compiled elsewhere and have no entry).
     Distinguishes a :reset scroll-replay of the identical cell (same digest
     → skip, closure slot still valid) from a genuine REDEFINITION (digest
     differs → recompile and rebind the slot).  Each REPL input is parsed
     from its own fresh [Lexing.from_string], so identical source text
     yields a byte-identical marshaled AST. *)
  fn_fingerprints : (string, string) Hashtbl.t;
  global_tir_tys : (string, March_tir.Tir.ty) Hashtbl.t;  (* bare_name -> TIR type, for display *)
  global_type_defs : (string, March_tir.Tir.type_def) Hashtbl.t;  (* type name -> TDVariant/TDRecord for display *)
  mutable stdlib_decls : March_ast.Ast.decl list;  (* cached for incremental lowering context *)
  mutable loaded_tir_types : March_tir.Tir.type_def list;  (* TIR type_defs from :load-ed modules, for ctor_info in expression fragments *)
  (* Per-session LLJIT (ORC backend only; [None] under clang, or before the
     first fragment if pre-warm failed).  This is deliberately NOT a
     module-level global: a process that creates several sessions (the test
     suites do; an embedder would) would otherwise share one JITDylib, and the
     second session's stdlib fragment would collide with the first's
     ("duplicate definition of symbol '_Eq$Int.eq'"), or — worse — silently
     resolve a stale definition left behind by a torn-down session.  One LLJIT
     per session mirrors the clang backend's natural per-session semantics
     (per-fragment .so + per-session dl handles closed by [cleanup]). *)
  mutable orc : Jit_orc.t option;
  (* The remote shell's program, lowered once per session (see
     [shell_compile]); [None] until the first input. *)
  mutable shell_prog : shell_prog option;
}

and shell_prog = {
  (* Lowered and TRMC'd, before mono: the program's fns, plus every library
     fn an earlier input lowered first. *)
  mutable sp_tir : March_tir.Tir.tir_module;
  (* The table lowering reads types from: the program's, plus each input's
     spans as it arrives. *)
  sp_type_map : (March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t;
}

(* Backend selector — see the plan file for the motivation.
   Resolution order: MARCH_JIT_BACKEND=clang|orc wins; otherwise ORC if
   libLLVM is present (measured 2026-08-23: 0.4-1 ms/fragment vs 210-290 ms
   for clang + dlopen), else clang.

   Resolution is LAZY (computed on first use, not at module init) so that
   non-JIT entry points (e.g. `march --compile`) never call [Jit_orc.available]
   and never dlopen libLLVM. Cached after the first call; tests can override
   via [set_backend_for_tests].

   Defined ABOVE [create] (moved from its original position further down this
   file) so that [create] can pre-warm the LLJIT at the end of construction —
   see the call to [get_orc t] there. *)
type backend = [ `Clang | `Orc ]

let backend : backend option ref = ref None

let resolve_backend () =
  match !backend with
  | Some b -> b
  | None ->
    let b =
      match Sys.getenv_opt "MARCH_JIT_BACKEND" with
      | Some "orc" -> `Orc
      | Some "clang" -> `Clang
      | Some _ -> `Clang (* unrecognized value: fall back to clang, as before *)
      | None -> if Jit_orc.available () then `Orc else `Clang
    in
    backend := Some b;
    b

let current_backend () = resolve_backend ()
let set_backend_for_tests b = backend := Some b
let backend_is_orc () = resolve_backend () = `Orc

(* Lazy-initialised, PER-SESSION LLJIT.  Only touched when backend_is_orc ()
   is true; libLLVM.dylib is loaded (process-wide, RTLD_GLOBAL) on the first
   Jit_orc.create in the process, so non-ORC builds pay no startup cost.
   Cached on the session record so each [t] owns exactly one LLJIT, disposed
   by [cleanup]. *)
let get_orc ctx =
  match ctx.orc with
  | Some j -> j
  | None ->
    let j = Jit_orc.create () in
    ctx.orc <- Some j; j

(* The REPL printer's atom-name tables; see [atom_name]. *)
let atom_lits : (int64, string) Hashtbl.t = Hashtbl.create 64
let atom_name_fn : nativeint ref = ref Nativeint.zero
let atom_value_fn : nativeint ref = ref Nativeint.zero

(** A REPL input's entry point panicked; carries the runtime's
    "panic: <msg>".  Raised instead of letting the runtime print its report
    and exit(1), which ended the whole session. *)
exception Fragment_panicked of string

type repl_guard = {
  g_word : nativeint; g_float : nativeint; g_void : nativeint;
  g_result : nativeint; g_message : nativeint; g_decrc : nativeint;
}

(* march_repl_guarded_* (runtime/march_runtime.c), resolved in [create]. *)
let repl_guard : repl_guard option ref = ref None

(** Call a REPL input's entry point [fptr] with its panic caught: the
    result word ([`Float]: the double's bits; [`Void]: 0), or
    [Fragment_panicked].  An unguarded call when the runtime has no guard. *)
let guarded_call (kind : [ `Word | `Float | `Void ]) (fptr : nativeint) : int64 =
  match !repl_guard with
  | None ->
    (match kind with
     | `Word -> Jit.call_void_to_int fptr
     | `Float -> Int64.bits_of_float (Jit.call_void_to_float fptr)
     | `Void -> Jit.call_void_to_void fptr; 0L)
  | Some g ->
    let entry = match kind with
      | `Word -> g.g_word | `Float -> g.g_float | `Void -> g.g_void in
    if Jit.call_ptr_to_ptr entry fptr <> Nativeint.zero then begin
      let m = Jit.call_void_to_ptr g.g_message in
      let msg = if m = Nativeint.zero then "panic" else begin
          let s = Jit.read_march_string m in
          ignore (Jit.call_ptr_to_ptr g.g_decrc m);
          s
        end in
      raise (Fragment_panicked msg)
    end else Jit.call_void_to_int g.g_result

let create ~runtime_so ?(clang="clang") ?(extra_libs = []) () =
  (* Per-process artifact dir.  A single shared "march_jit" dir raced when
     several JIT sessions ran concurrently (dune executes the test runners in
     parallel): one process's cleanup rmdir'd the dir while another's clang
     was still writing repl_<n>.so into it. *)
  let tmp_base = Filename.get_temp_dir_name () in
  let dir_prefix = "march_jit." in
  let tmp_dir = Filename.concat tmp_base
    (dir_prefix ^ string_of_int (Unix.getpid ())) in
  (* Sweep per-pid dirs left by SIGKILL'd sessions (cleanup only runs on
     clean exit): a dir is stale when its pid is no longer alive.
     MARCH_KEEP_LL opts out. *)
  if Sys.getenv_opt "MARCH_KEEP_LL" = None then begin
    try
      Array.iter (fun entry ->
        let plen = String.length dir_prefix in
        if String.length entry > plen && String.sub entry 0 plen = dir_prefix then
          match int_of_string_opt
                  (String.sub entry plen (String.length entry - plen)) with
          | Some pid when pid <> Unix.getpid () ->
            let alive =
              try Unix.kill pid 0; true
              with Unix.Unix_error (Unix.ESRCH, _, _) -> false
                 | Unix.Unix_error _ -> true (* EPERM etc: assume alive *)
            in
            if not alive then begin
              let dir = Filename.concat tmp_base entry in
              (try
                 Array.iter (fun f ->
                   try Sys.remove (Filename.concat dir f) with _ -> ()
                 ) (Sys.readdir dir)
               with _ -> ());
              (try Unix.rmdir dir with _ -> ())
            end
          | _ -> ()
      ) (Sys.readdir tmp_base)
    with _ -> ()
  end;
  (try Unix.mkdir tmp_dir 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  (* Clean artifacts left in our own dir by a prior session in this process
     whose cleanup didn't run (cleanup only runs on clean exit). *)
  if Sys.getenv_opt "MARCH_KEEP_LL" = None then begin
    try
      Array.iter (fun f ->
        try Sys.remove (Filename.concat tmp_dir f) with _ -> ()
      ) (Sys.readdir tmp_dir)
    with _ -> ()
  end;
  (* Load the runtime .so first so its symbols are globally available *)
  let rt_handle = Jit.dlopen runtime_so in
  (* Then the project's FFI shim, if any: a fragment calling an `extern`
     (a module's BLAS binding) resolves its C symbol from the global
     namespace, under ORC and clang+dlopen alike.  The interpreter loads the
     shim only on its own first extern call, which a JIT session never makes. *)
  List.iter (fun lib ->
      try ignore (Jit.dlopen lib)
      with Failure msg ->
        Printf.eprintf "march JIT: could not load %s (%s); extern calls will fail\n%!" lib msg)
    extra_libs;
  (* The printer's runtime atom-name source (see [atom_lits]).  A runtime
     too old to export it just leaves the printer on its own table. *)
  (try atom_name_fn := Jit.dlsym rt_handle "march_atom_name_cstr";
       atom_value_fn := Jit.dlsym rt_handle "march_atom_value_cstr"
   with Failure _ -> ());
  (* The panic guard [guarded_call] runs REPL inputs under; [None] with a
     runtime too old to export it (inputs then run unguarded, as before). *)
  (try
     let f = Jit.dlsym rt_handle in
     repl_guard := Some {
         g_word = f "march_repl_guarded_word";
         g_float = f "march_repl_guarded_float";
         g_void = f "march_repl_guarded_void";
         g_result = f "march_repl_guard_result";
         g_message = f "march_repl_guard_message";
         g_decrc = f "march_decrc" }
   with Failure _ -> repl_guard := None);
  let undef_flag = if is_macos () then " -undefined dynamic_lookup" else "" in
  (* Only macOS needs the explicit two-level runtime binding; Linux resolves
     RTLD_GLOBAL symbols correctly, so keep its link line unchanged. *)
  let rt_link = if is_macos () then " " ^ Filename.quote runtime_so else "" in
  let t = { runtime_so; clang; tmp_dir; undef_flag; rt_link;
    counter = 0; var_slots = []; next_slot = 0;
    handles = [rt_handle]; atom_drops = [];
    compiled_fns = Hashtbl.create 256; use_aliases = Hashtbl.create 8; poly_decls = [];
    wrap_defined = Hashtbl.create 64;
    fn_fingerprints = Hashtbl.create 64;
    global_tir_tys = Hashtbl.create 16;
    global_type_defs = Hashtbl.create 16;
    stdlib_decls = [];
    loaded_tir_types = [];
    orc = None; shell_prog = None } in
  (* Pre-warm this session's LLJIT so its one-time libLLVM-load + JIT-target-machine
     setup cost (~80-90 ms, previously paid on the FIRST REPL fragment) happens
     here at startup instead, overlapping with the rest of [create]'s work.
     Only touches [backend_is_orc ()] — defined below, referencing this
     module's [resolve_backend] — which is safe here because [create] is only
     reached from REPL/JIT entry points (bin/main.ml's `repl`/`warm-cache`/
     no-args-REPL branches and test helpers), never from `march --compile`,
     so lazily dlopen-ing libLLVM at this point never affects the compile path.

     Best-effort: [Jit_orc.create] can still raise even when [available ()]
     returned true (e.g. an ABI-mismatched or partially-broken libLLVM whose
     dlopen succeeds but whose LLJIT construction fails). Before pre-warm
     existed, that failure surfaced lazily on the FIRST fragment, inside
     repl.ml's per-expression `try ... with _ -> eval_via_interp ()`
     fallback — a graceful degrade to the interpreter, not a crash. Swallow
     the exception here so [create] can't kill REPL startup; on failure
     [t.orc] stays [None] and the first fragment's own [get_orc ctx]
     call retries construction and hits that same pre-existing fallback,
     preserving the pre-change failure surface exactly. *)
  if backend_is_orc () then (try ignore (get_orc t) with _ -> ());
  t

let alloc_slot ctx =
  let n = ctx.next_slot in
  ctx.next_slot <- n + 1;
  n

let next_id ctx =
  let n = ctx.counter in
  ctx.counter <- n + 1;
  n

(* See the .mli — test-only observability for the replay skip fast path. *)
let fragment_count ctx = ctx.counter

let profile_enabled = Sys.getenv_opt "MARCH_JIT_PROFILE" <> None
let time_phase name f =
  if profile_enabled then begin
    let t0 = Unix.gettimeofday () in
    let r = f () in
    let dt = Unix.gettimeofday () -. t0 in
    Printf.eprintf "[jit-prof] %-20s %6.1fms\n%!" name (dt *. 1000.);
    r
  end else f ()

(* Opaque per-fragment handle used by run_expr / run_decl to look up the
   fragment's exported init / main symbol.  Carries the clang dl_handle
   when the clang backend emitted a fresh .so; in ORC mode there is no
   per-fragment handle — symbols are resolved against the shared LLJIT. *)
type fragment_handle =
  | HClang of Jit.dl_handle
  | HOrc

(* Takes [ctx] because the ORC branch resolves against THIS session's LLJIT
   (see the [orc] field on [t]) — there is no process-wide instance. *)
let lookup_sym ctx (fh : fragment_handle) (sym : string) : nativeint =
  match fh with
  | HClang h -> Jit.dlsym h sym
  | HOrc     -> Jit_orc.lookup (get_orc ctx) sym

let compile_fragment_clang ctx (ir : string) : Jit.dl_handle =
  let n = ctx.counter - 1 in
  let ll_path = Filename.concat ctx.tmp_dir
    (Printf.sprintf "repl_%d.ll" n) in
  let so_path = Filename.concat ctx.tmp_dir
    (Printf.sprintf "repl_%d.so" n) in
  let keep_ll = Sys.getenv_opt "MARCH_KEEP_LL" <> None in
  (* When debugging is requested, mirror the IR to disk before compilation so
     the user can inspect the exact bytes we handed clang. The common path
     skips the file I/O entirely and pipes IR directly to clang's stdin. *)
  if keep_ll then begin
    let oc = open_out ll_path in
    output_string oc ir;
    close_out oc
  end;
  (* Compile to .so via stdin.
     -x ir -: read LLVM IR from stdin; avoids the .ll file write round-trip.
     runtime .so as an explicit link input (BEFORE -x ir so it is treated as a
     dylib, not IR): binds the fragment's runtime symbols (march_string_*, …)
     TWO-LEVEL to that exact dylib instead of leaving them to macOS flat-namespace
     -undefined dynamic_lookup resolution — which macOS 15's dyld resolves WRONG
     for the short-string-literal path (see specs/todos JIT miscompile). Prelude
     and prior-fragment symbols are not in the runtime .so, so they still fall to
     dynamic_lookup, preserving incremental compilation.
     -undefined dynamic_lookup (macOS): remaining undefined symbols resolve at
     dlopen time from RTLD_GLOBAL so later fragments can omit already-compiled
     stdlib.  -O0 -fno-lto: fragments are one-shot; no optimization benefit. *)
  let cmd = Printf.sprintf
    "%s -shared -fPIC -O0 -fno-lto%s%s -x ir -o %s - 2>&1"
    ctx.clang ctx.undef_flag ctx.rt_link so_path in
  let t_clang0 = if profile_enabled then Unix.gettimeofday () else 0. in
  let (ic, oc) = Unix.open_process cmd in
  output_string oc ir;
  close_out oc;
  let output = Buffer.create 256 in
  (try while true do Buffer.add_char output (input_char ic) done
   with End_of_file -> ());
  let status = Unix.close_process (ic, oc) in
  if profile_enabled then
    Printf.eprintf "[jit-prof]   clang              %6.1fms\n%!"
      ((Unix.gettimeofday () -. t_clang0) *. 1000.);
  (match status with
   | Unix.WEXITED 0 -> ()
   | _ ->
     (try Sys.remove so_path with _ -> ());
     (* On failure, dump IR to disk so the user can reproduce with clang
        directly. We did not necessarily write it earlier (stdin path). *)
     if not keep_ll then begin
       try
         let oc = open_out ll_path in
         output_string oc ir;
         close_out oc
       with _ -> ()
     end;
     failwith (Printf.sprintf "clang failed (IR preserved at %s): %s"
       ll_path (Buffer.contents output)));
  let t_dlo0 = if profile_enabled then Unix.gettimeofday () else 0. in
  let handle = Jit.dlopen so_path in
  if profile_enabled then
    Printf.eprintf "[jit-prof]   dlopen             %6.1fms\n%!"
      ((Unix.gettimeofday () -. t_dlo0) *. 1000.);
  ctx.handles <- handle :: ctx.handles;
  handle

(** Substring test (no Str dependency in this library).  Iterative on purpose:
    the haystack is a whole IR fragment (hundreds of KB), so a recursive
    scan would be a stack-depth hazard. *)
let contains_sub (hay : string) (needle : string) : bool =
  let n = String.length needle and h = String.length hay in
  if n = 0 then true
  else begin
    let found = ref false and i = ref 0 in
    while (not !found) && !i + n <= h do
      if hay.[!i] = needle.[0] && String.sub hay !i n = needle then found := true else incr i
    done;
    !found
  end

(* Backend dispatcher. In ORC mode we parse the IR straight into the session's
   LLJIT — no shared object, no dlopen, no per-fragment handle. The counter
   is assumed to already have been advanced (next_id called) by the caller,
   matching the clang path's invariant. *)
let compile_fragment_backend ctx (ir : string) : fragment_handle =
  if backend_is_orc () then begin
    let n = ctx.counter - 1 in
    let name = Printf.sprintf "repl_%d" n in
    let t0 = if profile_enabled then Unix.gettimeofday () else 0. in
    Jit_orc.add_ir (get_orc ctx) ~ir ~name;
    if profile_enabled then
      Printf.eprintf "[jit-prof]   orc_add_ir         %6.1fms\n%!"
        ((Unix.gettimeofday () -. t0) *. 1000.);
    HOrc
  end else
    HClang (compile_fragment_clang ctx ir)

(* Compile a fragment and register its atom names with the runtime, so
   anything the runtime renders (`println(:x(1))`, a hash, the value printer's
   [pp_atom]) can name them.  The table's own constructor does that when the
   clang backend dlopens the fragment, but ORC runs no @llvm.global_ctors.
   The register function is internal to its module, so the fragment gets an
   exported pair that calls it; [cleanup] unregisters before the code is
   freed.  Registration is idempotent, so the clang backend's double call is
   harmless. *)
let compile_fragment ctx (ir : string) : fragment_handle =
  if not (contains_sub ir "define internal void @march_atom_namer_register()")
  then compile_fragment_backend ctx ir
  else begin
    let n = ctx.counter - 1 in
    let sym what = Printf.sprintf "march_jit_atoms_%s_%d" what n in
    let thunk what fn =
      Printf.sprintf "\ndefine void @%s() {\nentry:\n  call void @%s()\n  ret void\n}\n"
        (sym what) fn in
    let handle = compile_fragment_backend ctx
        (ir ^ thunk "add" "march_atom_namer_register"
         ^ thunk "drop" "march_atom_namer_unregister") in
    Jit.call_void_to_void (lookup_sym ctx handle (sym "add"));
    ctx.atom_drops <- lookup_sym ctx handle (sym "drop") :: ctx.atom_drops;
    handle
  end

(** True if a TIR function name resolves to a C runtime symbol (i.e. mangle
    changes its name). Such functions are already in the runtime .so and must
    not be re-defined in a JIT fragment or LLVM will reject the double-define. *)
let is_c_runtime_fn name =
  March_tir.Llvm_builtins.has_c_mapping name

(** Run an emit with this session's already-compiled functions visible to
    the emitter as callable by name ([Llvm_ctx.with_repl_prior_fns]): a
    fragment can call a fn from an earlier fragment (a `:load`ed module's
    `Mod.f`) that is not in its own TIR, and only the on-use `declare` lets
    dlopen bind it.  Any other unknown callee is still an error. *)
let with_prior_fns ctx f =
  March_tir.Llvm_ctx.with_repl_prior_fns ctx.compiled_fns f

(** Classify functions into (new_fns, extern_fns) WITHOUT touching compiled_fns.
    - new_fns:    not yet compiled → will be defined in this fragment.
    - extern_fns: already compiled in a prior fragment or stdlib prelude →
                  need `declare` in the IR so LLVM IR is valid.
    C-runtime functions (already declared in emit_preamble) are excluded
    from both lists.

    IMPORTANT: this function is intentionally pure with respect to compiled_fns.
    Call [mark_compiled_fns] after a successful [compile_fragment] + dlopen to
    record new_fns as compiled.  Marking eagerly (before compilation) corrupts
    compiled_fns when compilation fails — see the file-level comment for the
    full explanation. *)
let partition_fns ctx (fns : March_tir.Tir.fn_def list)
    : March_tir.Tir.fn_def list * March_tir.Tir.fn_def list =
  let new_fns = ref [] and extern_fns = ref [] in
  List.iter (fun (f : March_tir.Tir.fn_def) ->
    if is_c_runtime_fn f.fn_name then ()
    else if Hashtbl.mem ctx.compiled_fns f.fn_name then
      extern_fns := f :: !extern_fns
    else
      new_fns := f :: !new_fns   (* no Hashtbl.replace — deferred to mark_compiled_fns *)
  ) fns;
  (List.rev !new_fns, List.rev !extern_fns)

(** Record [fns] as compiled in [ctx.compiled_fns].
    Must be called AFTER [compile_fragment] + dlopen succeed so that a
    failed compilation does not leave phantom entries that turn the next
    attempt's defines into incorrectly-declared externs. *)
let mark_compiled_fns ctx (fns : March_tir.Tir.fn_def list) =
  List.iter (fun (f : March_tir.Tir.fn_def) ->
    Hashtbl.replace ctx.compiled_fns f.fn_name ()
  ) fns

(** Fresh per-fragment `$clo_wrap` bookkeeping to hand to an emit entry point:
    the session's committed definitions to read, plus an empty pending set for
    this fragment's own [`Define] decisions.  Pure — nothing on [ctx] changes
    until [commit_wraps]. *)
let fresh_wrap_state ctx : March_tir.Llvm_emit.session_wraps =
  { sw_defined = ctx.wrap_defined; sw_pending = Hashtbl.create 8 }

(** Promote a fragment's pending `$clo_wrap` definitions into the session.

    EXACTLY the same discipline as [mark_compiled_fns], and it must be called in
    exactly the same places: AFTER [compile_fragment] + dlopen succeed.  A
    fragment that emitted a wrapper and then failed to compile materialized
    NOTHING, and the REPL keeps going (the failure is printed, not fatal) — so
    recording it at emission time would make the NEXT fragment emit a `declare`
    against a symbol that does not exist, turning a recoverable compile error
    into an unresolved-symbol failure, in a spot where the pre-dedupe code
    recovered by simply redefining the wrapper.  On the failure path the caller
    drops the state: it is a local value, so there is nothing to roll back. *)
let commit_wraps ctx (sw : March_tir.Llvm_emit.session_wraps) =
  Hashtbl.iter (fun k () -> Hashtbl.replace ctx.wrap_defined k ()) sw.sw_pending
module SS = Set.Make (String)

(** Rename every reference to the top-level fn [old_name] to [new_name]
    across a fragment's fn_defs (used when REDEFINING a REPL fn: the new
    version must be emitted under a session-unique symbol so it can't
    collide with the earlier fragment's definition — a hard duplicate-
    definition error in the ORC backend's single JITDylib, and a latent
    flat-namespace shadowing hazard under clang+dlopen).

    Capture-avoiding: a locally bound [old_name] (param, let, case binder,
    letrec) shadows the top-level fn, so references under such a binder are
    left alone.  Both [EApp] heads (direct calls, incl. self-recursion) and
    [AVar] atoms (the fn taken as a first-class value — emit_atom's top-fns
    wrap path) are renamed; [ADefRef]/literals are untouched.  Runs post-
    defun, so helper lambdas are separate fn_defs in the same list and get
    the same treatment. *)
let rename_top_fn_refs ~old_name ~new_name
    (fns : March_tir.Tir.fn_def list) : March_tir.Tir.fn_def list =
  let open March_tir.Tir in
  let rename_var bound (v : var) =
    if v.v_name = old_name && not (SS.mem old_name bound)
    then { v with v_name = new_name } else v
  in
  let rename_atom bound = function
    | AVar v -> AVar (rename_var bound v)
    | (ADefRef _ | ALit _) as a -> a
  in
  let bind bound (v : var) = SS.add v.v_name bound in
  let rec go bound e =
    let ra = rename_atom bound in
    match e with
    | EAtom a -> EAtom (ra a)
    | EApp (v, args) -> EApp (rename_var bound v, List.map ra args)
    | ECallPtr (f, args) -> ECallPtr (ra f, List.map ra args)
    | ELet (v, e1, e2) -> ELet (v, go bound e1, go (bind bound v) e2)
    | ELetRec (lfns, e2) ->
      (* The letrec's own names shadow throughout (bodies and continuation). *)
      let bound' = List.fold_left (fun b (f : fn_def) ->
        SS.add f.fn_name b) bound lfns in
      let lfns' = List.map (fun (f : fn_def) ->
        let fb = List.fold_left bind bound' f.fn_params in
        { f with fn_body = go fb f.fn_body }) lfns in
      ELetRec (lfns', go bound' e2)
    | ECase (scrut, branches, dflt) ->
      let branches' = List.map (fun (b : branch) ->
        let bb = List.fold_left bind bound b.br_vars in
        { b with br_body = go bb b.br_body }) branches in
      ECase (ra scrut, branches', Option.map (go bound) dflt)
    | ETuple atoms -> ETuple (List.map ra atoms)
    | ERecord fields -> ERecord (List.map (fun (n, a) -> (n, ra a)) fields)
    | EField (a, n) -> EField (ra a, n)
    | EUpdate (a, fields) ->
      EUpdate (ra a, List.map (fun (n, x) -> (n, ra x)) fields)
    | EAlloc (ty, atoms) -> EAlloc (ty, List.map ra atoms)
    | EStackAlloc (ty, atoms) -> EStackAlloc (ty, List.map ra atoms)
    | EFree a -> EFree (ra a)
    | EIncRC a -> EIncRC (ra a)
    | EDecRC a -> EDecRC (ra a)
    | EAtomicIncRC a -> EAtomicIncRC (ra a)
    | EAtomicDecRC a -> EAtomicDecRC (ra a)
    | EReuse (a, ty, atoms) -> EReuse (ra a, ty, List.map ra atoms)
    | ESeq (e1, e2) -> ESeq (go bound e1, go bound e2)
    | EAllocHole (tok, ty, atoms, hole) ->
      EAllocHole (Option.map ra tok, ty, List.map ra atoms, hole)
    | ESetField (obj, i, v) -> ESetField (ra obj, i, ra v)
  in
  List.map (fun (f : fn_def) ->
    let bound = List.fold_left bind SS.empty f.fn_params in
    { f with
      fn_name = (if f.fn_name = old_name then new_name else f.fn_name);
      fn_body = go bound f.fn_body }) fns

(** Build the [repl_slot_info list] passed to LLVM emit functions from
    the current [ctx.var_slots] list. *)
let prev_slots_of ctx : March_tir.Llvm_emit.repl_slot_info list =
  List.map (fun (bare, slot, ty) ->
    { March_tir.Llvm_emit.rs_bare = bare;
      rs_slot = slot;
      rs_ty   = ty })
    ctx.var_slots

(** Lower a single-expression module through the TIR pipeline.
    [repl_vars] are bare variable names of REPL globals that should be
    treated as borrowed by Perceus so they are never freed mid-session. *)
(* Every fragment lowered in this process gets its own lowering scope
   ([$repl<n>.]), so the structural names of its lambdas, join points and
   apply fns ([main$lam0] in every fragment otherwise) are distinct symbols
   across the per-fragment shared objects.  The stdlib precompile passes
   [~fragment:false]: its names must be the ones the CLI mints, since the
   cached .so is shared with it.  This replaces the persisted
   [lambda_counter=N] sentinel the .names file used to carry. *)
let fragment_seq = ref 0

(* TIR verifier (A1, lib/tir/tir_verify.ml) for the REPL/JIT pipeline, which
   does not go through Contract_pipeline: on under --verify-tir /
   MARCH_VERIFY_TIR=1.  No borrow map here (the REPL runs no
   Borrow.infer_module); a fragment may name a function an earlier fragment
   compiled, or a REPL global ([repl_vars]), neither of which is in this
   module. *)
let verify_repl ?(repl_vars = []) stage tir =
  if March_tir.Tir_verify.enabled () then
    March_tir.Tir_verify.enforce ~stage ?borrow_map:None
      ~known_fn:(fun n -> March_tir.Llvm_ctx.is_repl_prior_fn n || List.mem n repl_vars)
      tir;
  tir

let lower_module ~type_map ?(stdlib_context : March_ast.Ast.decl list = []) ?(repl_vars : string list = []) ?(fragment = true) ?(launch = false) ?(shadow_builtins = false) ?use_aliases ?(context_types : March_tir.Tir.type_def list = []) (m : March_ast.Ast.module_) =
  (* [~shadow_builtins:false] by default: fragments bind fns by bare name
     through closure slots, and [is_c_runtime_fn] already keeps a
     runtime-defined name out of a fragment; renaming here would desynchronise
     the two.  A whole program ([run_program]) passes [true], as the native
     build does: nothing later binds its fns by bare name, and without the
     rename a user fn named like an interface method (`show`) shares the
     method's TIR name, so mono can send the user's own call to the
     interface impl. *)
  if fragment then begin
    incr fragment_seq;
    March_tir.Lower_state.set_fragment_scope (Printf.sprintf "$repl%d." !fragment_seq)
  end;
  (match use_aliases with
   | Some t -> March_tir.Lower_state.repl_use_seed := t
   | None -> ());
  let tir =
    (* If the stdlib precompile was unavailable its modules arrive inline.
       Keep their bindings for later prompts, but never lower proof bodies. *)
    let m =
      if fragment then { m with mod_decls = March_desugar.Lemma_erase.blank_lemmas m.mod_decls }
      else m
    in
    Fun.protect ~finally:(fun () ->
        March_tir.Lower_state.set_fragment_scope "";
        March_tir.Lower_state.repl_use_seed := Hashtbl.create 0)
      (fun () -> March_tir.Lower.lower_module ~type_map ~stdlib_context ~shadow_builtins ~launch m) in
  (* Ocap phase 7: in a test build (`--jit --test`) every interceptable
     operation goes through its dispatch wrapper, as natively; the wrappers
     themselves are compiled into the test build's prelude. *)
  let tir =
    if !March_typecheck.Typecheck.test_build then March_tir.Mock_dispatch.rewrite tir else tir in
  (* Run-time frames for `restrict` blocks and function `needs` clauses, as
     the native pipeline (bin/main.ml) adds them right after lowering. *)
  let tir, restricts_kept =
    March_tir.Auth_rt.restricts tir ~sites:March_tir.Lower.restrict_sites in
  let tir, frames_kept = March_tir.Auth_rt.frames tir ~needs:March_tir.Lower.fn_needs_tbl in
  let tir, grants_kept = March_tir.Auth_rt.grants tir ~tbl:March_tir.Lower.fn_grant_tbl in
  let tir, edges_kept = March_tir.Auth_rt.edges tir in
  let has_frames = frames_kept || restricts_kept || grants_kept || edges_kept
                   || !March_tir.Lower.mock_sites > 0 in
  (* Function values capture the authority they are made under (Task 5).
     A REPL fragment always runs the pass: its lambda can be called by a
     later fragment's framed fn, which this fragment's [has_frames] cannot
     see.  The precompiled stdlib ([~fragment:false]) only when it has a
     frame itself: its shared object registers no closure drops, so a
     captured self-recursive helper's environment would leak there
     (specs/todos/2026-11-16-ocap-p4-capture-gaps.md). *)
  let tir = March_tir.Auth_rt.captures tir ~has_frames ~repl:fragment in
  (* ...and judges capability operations with the C runtime's policy
     (lib/tir/auth_native.ml), as a native binary does. *)
  let tir = March_tir.Auth_native.retarget tir in
  (* Match the compiled pipeline: bin/main.ml runs Trmc.transform_module
     immediately post-lower (pre-mono), and without it a function behaves
     differently in the REPL than when compiled.  The position matters as much
     as the call — by defun the stdlib's nested `go` helpers are closures
     invoked via ECallPtr, so self-recursion is no longer syntactically visible
     and the transform would silently see nothing.  Unconditional, like the
     compiled pipeline, and idempotent, so re-lowering an already-transformed
     module is a no-op. *)
  let tir = verify_repl ~repl_vars "tir-lower" tir in
  let tir = verify_repl ~repl_vars "tir-trmc" (March_tir.Trmc.transform_module tir) in
  let iface_methods = March_tir.Lower.get_iface_methods () in
  let tir = verify_repl ~repl_vars "tir-mono" (March_tir.Mono.monomorphize ~iface_methods ~context_types tir) in
  (* Policy audit — report any Tagged(_, P) violations before defun. *)
  let violations = March_tir.Policy_dce.audit tir in
  List.iter (fun (_fn_name, msg) ->
    Printf.eprintf "Error: %s\n\n" msg
  ) violations;
  let tir = verify_repl ~repl_vars "tir-defun" (March_tir.Defun.defunctionalize tir) in
  (* [~repl:true] must track [Llvm_emit]'s [ctx.repl] exactly (every emission
     path in this file passes [~repl:true]): it is what tells Perceus that a
     capture-free closure is a real per-materialization [march_alloc] here
     rather than the immortal static global [static_closure_ok] gives the
     native build, and therefore needs a callee-side release. *)
  (* The REPL never unboxes aggregates: a fragment's result thunk is called as
     [void -> ptr] and its value printed by walking a heap cell, so a struct
     returned in registers would be read as a pointer.  One table with
     unboxing off, handed to every pass this fragment runs (and matching the
     [~repl:true] ctx the emitter builds), replaces the old process-wide
     [force_disable] latch. *)
  (* A fragment runs the native pipeline's RC passes around Perceus
     (Contract_pipeline), as the remote shell's fragments do
     ([shell_compile]; specs/progress/2026-10-08-shell-slot-and-drop-leaks.md):
     - [Known_call] first: a local closure only ever called (`List.filter`'s
       `go`) becomes a direct call of its apply function, the shape
       [Drop.run] recognises as owning its captures.  Without it nothing
       released the predicate it captured: one closure per call.
     - [Drop.run] after: without it a [dec_rc] of a list, record or variant
       the code does not take apart freed its top cell and orphaned the rest.
     The stdlib precompile ([~fragment:false]) runs them too: every
     fragment calls the prelude's compiled stdlib, so a shallow release there
     (Show$List.show's intermediate lists) leaked on every input whatever the
     fragment itself did.  The prelude registers no closure releases, so a
     stdlib closure released through its function type stays shallow. *)
  let tir =
    if March_tir.Pass_switch.on "known-call-pre"
    then verify_repl ~repl_vars "tir-known-call"
        (March_tir.Known_call.run ~changed:(ref false) tir)
    else tir in
  let k_table = March_tir.Kind.of_module ~unboxing:false tir in
  let borrow_map = March_tir.Borrow.infer_module ~k_table tir in
  let tir = verify_repl ~repl_vars "tir-perceus"
      (March_tir.Perceus.perceus ~repl:true ~repl_vars ~k_table ~borrow_map tir) in
  let tir = verify_repl ~repl_vars "tir-drop" (March_tir.Drop.run ~k_table ~borrow_map tir) in
  verify_repl ~repl_vars "tir-escape" (March_tir.Escape.escape_analysis ~k_table tir)

(* ── Heap pretty-printer ───────────────────────────────────────────── *)
(* March heap layout (march_hdr):
     offset  0: int64_t rc
     offset  8: int32_t tag
     offset 12: int32_t pad
   Fields start at offset 16, 8 bytes each.
   TInt/TBool/TUnit fields are stored as int64.
   TFloat fields are stored as double (same 8-byte slot, read bits) ONLY
   when the field's declared type is concrete; in an erased slot (List/
   Option/Result payloads, tuples, generic ctor args) a Float is a
   march_alloc_float box pointer — see [pp_float_word].
   All other fields (TString, TCon, TTuple, …) are stored as pointers.

   Built-in variant tag assignments (determined by constructor order in lower.ml):
     List:   Nil=0, Cons=1  (Cons fields: [head, tail])
     Option: None=0, Some=1 (Some fields: [value])
     Result: Ok=0,  Err=1   (Ok fields: [value]; Err fields: [value])
*)

(** Read the constructor tag from a heap object (int32 at offset 8). *)
let heap_tag (ptr : nativeint) : int =
  Jit.read_i32_at ptr 8

(** Read field i (0-based) as an int64 (for TInt/TBool/TUnit/TFloat). *)
let field_i64 (ptr : nativeint) (i : int) : int64 =
  Jit.read_i64_at ptr (16 + i * 8)

(** Read field i (0-based) as a pointer (for TString/TCon/TTuple/etc.). *)
let field_ptr (ptr : nativeint) (i : int) : nativeint =
  Jit.read_ptr_at ptr (16 + i * 8)

(** [MARCH_FLOAT_TAG] in runtime/march_runtime.h: the tag of a
    [march_float_box] {rc, tag, pad, double val}. *)
let march_float_tag = -3

(** [MARCH_STRING_TAG] there. *)
let march_string_tag = -1

(** Is [w] a [march_float_box] pointer?  Never dereferences an odd (tagged
    scalar) or null word. *)
let is_float_box (w : nativeint) : bool =
  w <> Nativeint.zero && Nativeint.logand w 1n = 0n
  && heap_tag w = march_float_tag

(** Render a Float held in one machine word.

    Where it lives decides how it is stored (float-boxing stage 2,
    [Llvm_ctx.coerce]'s ("double","ptr") arm): a slot whose DECLARED type is
    erased — a List's Cons head, Option/Result payloads, tuple slots, a
    generic user ctor's field ([~erased:true], the printer's [~tagged]) —
    holds a [march_alloc_float] BOX pointer.  A concrete Float field (a
    record's, or a ctor declared at Float) holds the raw double bits.
    Reading a box pointer as raw bits prints denormal garbage like
    2.15e-313 for every element — which is what every List(Float) at the
    JIT prompt printed until 2026-09-24.  The box tag is checked before
    reading, so a raw-bits word that reached an erased-slot read still
    falls back to the bits instead of being dereferenced as a box. *)
let pp_float_word ~erased (w : nativeint) : string =
  let bits =
    if erased && is_float_box w then Jit.read_i64_at w 16
    else Int64.of_nativeint w in
  Printf.sprintf "%g" (Int64.float_of_bits bits)

(** Collect free TVars from a type_def's constructor payload signatures,
    preserving first-seen order.  Used to align TCon type-args with TVars
    in payload types for user ADT pretty-printing. *)
let collect_tvars (td : March_tir.Tir.type_def) : string list =
  let open March_tir.Tir in
  let seen = Hashtbl.create 4 in
  let order = ref [] in
  let rec walk = function
    | TVar s ->
      if not (Hashtbl.mem seen s) then begin
        Hashtbl.add seen s ();
        order := s :: !order
      end
    | TCon (_, args) | TTuple args -> List.iter walk args
    | TFn (args, r) -> List.iter walk args; walk r
    | TPtr t -> walk t
    | TRecord fs -> List.iter (fun (_, t) -> walk t) fs
    | TInt | TFloat | TBool | TString | TUnit -> ()
  in
  (match td with
   | TDVariant (_, ctors) ->
     List.iter (fun (_, args) -> List.iter walk args) ctors
   | TDRecord (_, fs) ->
     List.iter (fun (_, t) -> walk t) fs
   | TDClosure _ -> ());
  List.rev !order

let rec subst_ty (bindings : (string * March_tir.Tir.ty) list) (t : March_tir.Tir.ty) : March_tir.Tir.ty =
  let open March_tir.Tir in
  match t with
  | TVar s -> (try List.assoc s bindings with Not_found -> TVar s)
  | TCon (n, args) -> TCon (n, List.map (subst_ty bindings) args)
  | TTuple args -> TTuple (List.map (subst_ty bindings) args)
  | TFn (args, r) -> TFn (List.map (subst_ty bindings) args, subst_ty bindings r)
  | TPtr t -> TPtr (subst_ty bindings t)
  | TRecord fs -> TRecord (List.map (fun (n, t) -> (n, subst_ty bindings t)) fs)
  | TInt | TFloat | TBool | TString | TUnit as t -> t

(** Resolve a TIR type-constructor name to the key [type_defs] is actually
    stored under.

    A type declared inside a module is registered by [Lower] under its
    module-qualified name ("Logger.Level"), but a TIR type referring to it —
    the `fn_ret_ty` of a REPL expression fragment, or a constructor's declared
    field type — is spelled with the BARE name ("Level").  Every printer
    lookup is by exact name, so before stdlib type_defs were registered at all
    this mismatch was invisible: the lookup missed either way.  With them
    registered it is the whole difference between `Warn` and `#<tag:2>` — and
    worse for a niche/enum type, where a missed lookup means [is_raw_word_ty]
    says "heap cell" about a raw word and the printer dereferences an integer.

    Exact match wins.  Otherwise accept a suffix match only when it is
    UNIQUE: stdlib has several modules declaring a `Level` or an `Error`, and
    guessing between them would print a confidently wrong constructor name.
    Ambiguous (or absent) resolves to the original name, which lands on the
    pre-existing `#<tag:N>` rendering — uninformative, but not a lie.

    Display only.  Codegen's own numbering is keyed by the type-qualified
    ctor name that [Lower] emits and never goes through here. *)
let canonical_type_name ~type_defs (name : string) : string =
  (* Never re-point a name the printer special-cases: `TCon ("Option", _)` has
     its own arm, and a stdlib module that happened to declare its own
     `Foo.Option` would otherwise steal the builtin's rendering. *)
  if List.mem name [ "List"; "Option"; "Result"; "Map"; "Set"; "Array" ] then name
  else if Hashtbl.mem type_defs name then name
  else begin
    let suffix = "." ^ name in
    let sl = String.length suffix in
    let matches =
      Hashtbl.fold (fun k _ acc ->
        let kl = String.length k in
        if kl > sl && String.sub k (kl - sl) sl = suffix then k :: acc else acc)
        type_defs [] in
    match matches with [ k ] -> k | _ -> name
  end

(** [canonical_type_name] lifted over a whole type, so nested field types
    ([Option(Level)], a record field, a tuple element) resolve too. *)
let rec qualify_ty ~type_defs (t : March_tir.Tir.ty) : March_tir.Tir.ty =
  let open March_tir.Tir in
  let q = qualify_ty ~type_defs in
  match t with
  | TCon (n, args) -> TCon (canonical_type_name ~type_defs n, List.map q args)
  | TTuple args -> TTuple (List.map q args)
  | TFn (args, r) -> TFn (List.map q args, q r)
  | TPtr t -> TPtr (q t)
  | TRecord fs -> TRecord (List.map (fun (n, t) -> (n, q t)) fs)
  | TVar _ | TInt | TFloat | TBool | TString | TUnit -> t

(** Representation of the variant type [name] as codegen sees it.

    The pretty-printer MUST agree with [Repr] here: an expression fragment is
    emitted with the same type_defs, so a niche/newtype value never reaches
    the printer as a heap cell at all — it arrives as the raw payload word
    (e.g. `X(7)` of `type T = X(Int) | Y` is the tagged integer 15, with no
    cell to read a tag from).  Reading such a word as a pointer prints
    nonsense at best and faults at worst.

    [repr_of_ty] reads a generic type's payload out of the TCon's type args, so
    a NON-generic Option-shaped type (no args) comes back [Boxed]; that is what
    [niche_repr_of_concrete] recovers, exactly as codegen's own decode sites do. *)
let variant_repr ~type_defs (name : string) (args : March_tir.Tir.ty list)
    : March_tir.Kind.repr =
  let defs = Hashtbl.fold (fun _ td acc -> td :: acc) type_defs [] in
  (* REPL: nothing is ever unboxed, so a shape-only table answers this. *)
  let kt = March_tir.Kind.build ~unboxing:false
      ~collision_set:(March_tir.Collision_set.compute defs) defs in
  match March_tir.Kind.repr_of kt (March_tir.Tir.TCon (name, args)) with
  | March_tir.Kind.Boxed when args = [] ->
    (match March_tir.Kind.niche_repr_of_concrete kt name with
     | Some r -> r
     | None -> March_tir.Kind.Boxed)
  (* Abstract-arg niche path, mirroring [Llvm_case]'s [effective_repr]: a
     niche-shaped type applied to a still-abstract argument (e.g. a bare
     `Nothing2` whose element type never got resolved) is Boxed by
     [repr_of_ty] — [niche_payload_ok] is false for a TVar — but codegen
     emits Niche anyway, under the erased convention. *)
  | March_tir.Kind.Boxed
    when args <> []
      && List.exists (function March_tir.Tir.TVar _ -> true | _ -> false) args
      && March_tir.Kind.is_niche_shaped kt name ->
    March_tir.Kind.Niche { payload = March_tir.Tir.TVar "_"; tagged = false }
  | r -> r

(** Split an Option-shaped variant's ctors into (nullary name, single name). *)
let niche_ctor_names (ctors : (string * March_tir.Tir.ty list) list) =
  match ctors with
  | [ (n, []); (s, [_]) ] -> Some (n, s)
  | [ (s, [_]); (n, []) ] -> Some (n, s)
  | _ -> None

(** A constructor payload slot is low-bit tagged exactly when the DECLARED
    field type is erased (a TVar): those slots are `ptr`-typed, so a scalar
    stored there is coerced to (v<<1)|1.  A field declared at a concrete
    scalar type gets a real i64/double slot and is stored raw.  The decision
    must be made on the declaration's own type, BEFORE substituting the
    TCon's type args in — the substituted type is what the value means, not
    how it is stored. *)
let field_is_tagged (declared : March_tir.Tir.ty) =
  match declared with March_tir.Tir.TVar _ -> true | _ -> false

(** Which constructor of [name] carries heap tag [tag]?

    NOT simply [tag] itself.  Ordinary variants are numbered 0..n-1, so the
    tag is the index — but an actor-message type, or a type whose SHORT name
    is declared by two or more modules, is numbered from a global counter
    (0x0100_0000 / 0x0200_0000 upward) precisely so its constructors cannot
    be confused with another type's.  [ctor_tags] is that numbering, obtained
    from the same [Llvm_toplevel.variant_ctor_tags] the fragment was compiled
    through, so the two cannot disagree.

    This only started biting the REPL when stdlib's type_defs became visible
    to expression fragments: stdlib declares both a `Color` and a
    `Plot.Color`, so a prompt-declared `type Color = Red | Green | Blue` lands
    in a collision set the moment stdlib is in the list, so its tags jump into the global range and "tag = index" silently
    became false.  A type absent from [ctor_tags] keeps the ordinary reading. *)
let ctor_index_of_tag ~ctor_tags (name : string) (tag : int) : int option =
  match Hashtbl.find_opt ctor_tags name with
  | None -> Some tag
  | Some tags ->
    let rec go i = function
      | [] -> None
      | t :: rest -> if t = tag then Some i else go (i + 1) rest in
    go 0 tags

(** Atom names for the printer.  Atoms compile to nameless FNV-1a hashes
    ([Llvm_ctx.atom_hash]), so rendering one needs a hash -> name table.
    Two sources, tried in order:
    - [atom_lits]: every atom literal in a fragment this process lowered
      ([record_atom_lits]), covering atoms typed at the prompt — a fragment
      like `Some(:a)` never calls atom_to_string, so it registers no table
      with the runtime;
    - the runtime's registry ([march_atom_name_cstr], dlsym'd into
      [atom_name_fn] by [create]): the stdlib precompile registers its table
      there, covering atoms a precompiled stdlib fn returned (UUID.parse's
      :invalid), whose literal no fragment ever contains.
    Process-wide, not per-session: a hash is a pure function of the name, so
    a name learned by another session can only be right.  The two tables
    themselves are defined above [create], which fills [atom_name_fn]. *)

(** Record every atom literal in [fns] in [atom_lits]. *)
let record_atom_lits (fns : March_tir.Tir.fn_def list) : unit =
  let open March_tir.Tir in
  let atom = function
    | ALit (March_ast.Ast.LitAtom name) ->
      Hashtbl.replace atom_lits (March_tir.Llvm_ctx.atom_hash name) name
    | ALit _ | AVar _ | ADefRef _ -> () in
  let rec go = function
    | EAtom a | EField (a, _) | EFree a | EIncRC a | EDecRC a
    | EAtomicIncRC a | EAtomicDecRC a -> atom a
    | EApp (_, args) -> List.iter atom args
    | ECallPtr (f, args) -> atom f; List.iter atom args
    | ELet (_, e1, e2) | ESeq (e1, e2) -> go e1; go e2
    | ELetRec (lfns, e2) ->
      List.iter (fun (f : fn_def) -> go f.fn_body) lfns; go e2
    | ECase (scrut, branches, dflt) ->
      atom scrut;
      List.iter (fun (b : branch) -> go b.br_body) branches;
      Option.iter go dflt
    | ETuple atoms | EAlloc (_, atoms) | EStackAlloc (_, atoms) ->
      List.iter atom atoms
    | ERecord fields -> List.iter (fun (_, a) -> atom a) fields
    | EUpdate (a, fields) -> atom a; List.iter (fun (_, x) -> atom x) fields
    | EReuse (a, _, atoms) -> atom a; List.iter atom atoms
    | EAllocHole (tok, _, atoms, _) -> Option.iter atom tok; List.iter atom atoms
    | ESetField (obj, _, v) -> atom obj; atom v
  in
  List.iter (fun (f : fn_def) -> go f.fn_body) fns

(** Render the atom hash [h] as ":name", or ":<atom>" (the compiled
    fallback's spelling) when neither table knows it. *)
let atom_name (h : int64) : string =
  match Hashtbl.find_opt atom_lits h with
  | Some name -> ":" ^ name
  | None ->
    let from_runtime =
      if !atom_name_fn = Nativeint.zero then None
      else Jit.call_atom_name !atom_name_fn h in
    Option.value from_runtime ~default:":<atom>"

(** An Atom word: a nullary atom (odd, its name hash) prints `:name`; a
    payload atom (an even cell, [Tir_names.atom_cell_ctor]) is rendered by the
    runtime, which reads each payload slot through the descriptor the cell
    carries, so it prints as `to_string` and the interpreter have it.  Its
    names come from the runtime's registry, which [compile_fragment] gives
    every fragment's atoms. *)
let pp_atom (w : nativeint) : string =
  if Nativeint.logand w 1n = 1n || w = Nativeint.zero then
    atom_name (Int64.of_nativeint w)
  else if !atom_value_fn = Nativeint.zero then "#<atom>"
  else Jit.call_atom_value !atom_value_fn w

(** A String value as the REPL prints it: the interpreter REPL's spelling
    ([Eval_runtime.value_to_string]), which is the test report's: quotes,
    a backslash and control characters escaped, UTF-8 left as it is.  OCaml's
    [%S] escaped every byte >= 0x80, so "café" printed as "caf\195\169". *)
let quote_string = March_errors.Test_report.quote

(** Pretty-print a March heap value given its TIR type.
    [type_defs] provides user-declared TDVariant/TDRecord lookups for
    non-builtin TCon names.  Recursion is bounded to depth 64. *)
let rec pp_heap_value ?(depth=0) ~type_defs ~ctor_tags (ty : March_tir.Tir.ty) (ptr : nativeint) : string =
  if depth > 64 then "#<...>"
  else
  let open March_tir.Tir in
  (* Resolve bare module-type names to their registered keys before ANY
     lookup below, including [variant_repr]'s — a missed lookup here decides
     heap-cell-vs-raw-word, not just which name gets printed.  Idempotent, so
     the recursive calls re-entering here cost only a hash hit. *)
  let ty = qualify_ty ~type_defs ty in
  match ty with
  (* An atom is a raw word: a nullary atom's hash, or a payload-atom cell. *)
  | TCon ("Atom", []) -> pp_atom ptr
  (* Niche / newtype types are NOT heap cells: [ptr] is the raw payload word
     (or 0 for a niche's nullary ctor), so these must be decoded before the
     null guard and before any tag read. *)
  | TCon (name, args) when (match Hashtbl.find_opt type_defs name with
                            | Some (TDVariant _) -> true | _ -> false)
                        && (match variant_repr ~type_defs name args with
                            (* [Kind.Unboxed] never reaches the REPL: its table is
                               built with [~unboxing:false], so its aggregates
                               stay Boxed heap cells.  Grouped with Boxed so
                               the printer stays correct if that changes. *)
                            | March_tir.Kind.Boxed
                            | March_tir.Kind.Unboxed _ -> false | _ -> true) ->
    let ctors = match Hashtbl.find type_defs name with
      | TDVariant (_, cs) -> cs | _ -> [] in
    let bindings =
      try List.combine (collect_tvars (Hashtbl.find type_defs name)) args
      with Invalid_argument _ -> [] in
    (match variant_repr ~type_defs name args with
     | March_tir.Kind.Niche { payload; tagged } ->
       (match niche_ctor_names ctors with
        | None -> Printf.sprintf "#<niche:%nd>" ptr
        | Some (nullary, single) ->
          if ptr = Nativeint.zero then nullary
          else Printf.sprintf "%s(%s)" single
                 (pp_word ~depth ~type_defs ~ctor_tags ~tagged (subst_ty bindings payload) ptr))
     | March_tir.Kind.Newtype payload ->
       (match ctors with
        | [ (ctor, [ declared ]) ] ->
          Printf.sprintf "%s(%s)" ctor
            (pp_word ~depth ~type_defs ~ctor_tags ~tagged:(field_is_tagged declared)
               (subst_ty bindings payload) ptr)
        | _ -> Printf.sprintf "#<newtype:%nd>" ptr)
     (* Unreachable: the guard above already excluded Boxed and Unboxed.
        Rendered rather than asserted — a printer must never take the REPL
        down. *)
     | March_tir.Kind.Boxed | March_tir.Kind.Unboxed _ ->
       Printf.sprintf "#<%s:%nd>" name ptr)
  | _ ->
  if ptr = Nativeint.zero then "#<null>"
  else
  match ty with
  | TString ->
    (* march_string layout: {rc:i64, tag:i32, pad:i32, len:i64, data:char[]} *)
    quote_string (Jit.read_march_string ptr)
  | TCon ("List", [elem_ty]) ->
    pp_list ~depth ~type_defs ~ctor_tags elem_ty ptr
  | TCon ("Option", [inner_ty]) ->
    let tag = heap_tag ptr in
    if tag = 0 then "None"
    else
      let v = pp_field ~depth ~type_defs ~ctor_tags ~tagged:true inner_ty ptr 0 in
      Printf.sprintf "Some(%s)" v
  | TCon ("Result", [ok_ty; err_ty]) ->
    let tag = heap_tag ptr in
    if tag = 0 then Printf.sprintf "Ok(%s)" (pp_field ~depth ~type_defs ~ctor_tags ~tagged:true ok_ty ptr 0)
    else         Printf.sprintf "Err(%s)" (pp_field ~depth ~type_defs ~ctor_tags ~tagged:true err_ty ptr 0)
  | TTuple tys ->
    (* Tuple fields use the uniform slot convention: scalars are low-bit
       tagged (matching ETuple's coerce-to-ptr store), so untag scalar views. *)
    let fields = List.mapi (fun i ty -> pp_field ~depth ~type_defs ~ctor_tags ~tagged:true ty ptr i) tys in
    Printf.sprintf "(%s)" (String.concat ", " fields)
  | TCon (name, args) when Hashtbl.mem type_defs name ->
    let td = Hashtbl.find type_defs name in
    (match td with
     | TDVariant (_, ctors) ->
       let tag = heap_tag ptr in
       (match Option.bind (ctor_index_of_tag ~ctor_tags name tag)
                (List.nth_opt ctors) with
        | None -> Printf.sprintf "#<tag:%d>" tag
        | Some (ctor_name, payload_tys) ->
          let tvars = collect_tvars td in
          let bindings =
            try List.combine tvars args
            with Invalid_argument _ -> []
          in
          if payload_tys = [] then ctor_name
          else
            let fields = List.mapi (fun i declared ->
              pp_field ~depth ~type_defs ~ctor_tags ~tagged:(field_is_tagged declared)
                (subst_ty bindings declared) ptr i
            ) payload_tys in
            Printf.sprintf "%s(%s)" ctor_name (String.concat ", " fields))
     | TDRecord (_, fs) ->
       let fields = List.mapi (fun i (fname, fty) ->
         (* Record scalar fields are stored UNTAGGED (same layout as tuples),
            not payload-tagged like ADT constructor args. *)
         Printf.sprintf "%s: %s" fname
           (pp_field ~depth ~type_defs ~ctor_tags ~tagged:false fty ptr i)
       ) fs in
       Printf.sprintf "{%s}" (String.concat ", " fields)
     | TDClosure _ -> Printf.sprintf "#<tag:%d>" (heap_tag ptr))
  | TRecord fs ->
    (* Structural record — sorted alphabetically by Lower.convert_ty/lower_ty.
       Scalar fields are stored UNTAGGED (like tuple slots), not as
       payload-tagged ADT fields. *)
    let fields = List.mapi (fun i (fname, fty) ->
      Printf.sprintf "%s: %s" fname
        (pp_field ~depth ~type_defs ~ctor_tags ~tagged:false fty ptr i)
    ) fs in
    Printf.sprintf "{%s}" (String.concat ", " fields)
  | _ ->
    (* Unknown heap type: show tag for basic orientation; guard null *)
    if ptr = Nativeint.zero then "#<null>"
    else Printf.sprintf "#<tag:%d>" (heap_tag ptr)

and pp_list ?(depth=0) ~type_defs ~ctor_tags elem_ty (ptr : nativeint) : string =
  let buf = Buffer.create 32 in
  Buffer.add_char buf '[';
  let cur = ref ptr in
  let first = ref true in
  let count = ref 0 in
  let max_elems = 10000 in
  (* Traverse Cons chain; stop at Nil (tag=0), null, or cap *)
  while !cur <> Nativeint.zero && heap_tag !cur <> 0 && !count < max_elems do
    if not !first then Buffer.add_string buf ", ";
    first := false;
    (* Cons payload scalars ARE tagged — pass tagged:true. *)
    Buffer.add_string buf (pp_field ~depth ~type_defs ~ctor_tags ~tagged:true elem_ty !cur 0);
    cur := field_ptr !cur 1;  (* tail is field 1 of Cons *)
    incr count
  done;
  if !count = max_elems then Buffer.add_string buf ", ...";
  Buffer.add_char buf ']';
  Buffer.contents buf

and pp_field ?(depth=0) ~type_defs ~ctor_tags ~tagged (ty : March_tir.Tir.ty) (ptr : nativeint) (i : int) : string =
  let open March_tir.Tir in
  match ty with
  | TFloat ->
    (* An erased slot ([tagged]) holds a float BOX pointer; a concrete one
       the raw double bits — see [pp_float_word]. *)
    pp_float_word ~erased:tagged (Int64.to_nativeint (field_i64 ptr i))
  | TInt | TBool | TUnit ->
    pp_word ~depth ~type_defs ~ctor_tags ~tagged ty (Int64.to_nativeint (field_i64 ptr i))
  | _ -> pp_word ~depth ~type_defs ~ctor_tags ~tagged ty (field_ptr ptr i)

(** Render a value held in a single machine word — a constructor field just
    read out of a cell, or the whole value of a niche/newtype type.
    [tagged] says the word holds a low-bit-tagged scalar (value<<1)|1. *)
and pp_word ?(depth=0) ~type_defs ~ctor_tags ~tagged (ty : March_tir.Tir.ty) (w : nativeint) : string =
  let open March_tir.Tir in
  let scalar () =
    let v = Int64.of_nativeint w in
    (* ARITHMETIC shift: a tagged word is (v<<1)|1 for a signed v, so a
       logical shift turns -1 (all ones) into max_int. *)
    if tagged then Int64.shift_right v 1 else v
  in
  match ty with
  | TInt  -> Int64.to_string (scalar ())
  | TBool -> if scalar () = 0L then "false" else "true"
  | TUnit -> "()"
  | TFloat -> pp_float_word ~erased:tagged w
  | TCon ("Atom", []) ->
    (* An atom is a ptr-typed word stored raw in every slot, erased or not
       (Kind): a nullary atom's odd hash or a payload atom's cell. *)
    pp_atom w
  | TVar _ ->
    (* Erased slot: a scalar is low-bit tagged, a heap value is an aligned
       pointer.  Decide from the word itself — dereferencing a tagged scalar
       as a cell would read unmapped memory. *)
    if Nativeint.logand w 1n = 1n then
      Int64.to_string (Int64.shift_right (Int64.of_nativeint w) 1)
    else if w = Nativeint.zero then "null"
    else if is_float_box w then pp_float_word ~erased:true w
    else if heap_tag w = march_string_tag then quote_string (Jit.read_march_string w)
    else Printf.sprintf "#<tag:%d>" (heap_tag w)
  | _ ->
    (* A zero word is a niche type's nullary ctor (`None` in a list of
       Options), which only [pp_heap_value]'s niche arm can name; anything
       else it answers "#<null>" for, spelled "null" here as before. *)
    (match pp_heap_value ~depth:(depth + 1) ~type_defs ~ctor_tags ty w with
     | "#<null>" -> "null"
     | s -> s)

(** True when a value of [ty] is NOT a heap pointer but the raw payload word
    of a niche/newtype representation — the two cases where the "small word =
    plain integer" fallback in [run_expr] would print `15` instead of `X(7)`,
    and where a raw 0 means the nullary constructor rather than a null value. *)
let is_raw_word_ty ~type_defs (ty : March_tir.Tir.ty) =
  (* Same resolution [pp_heap_value] applies: a bare `Level` that fails to
     find `Logger.Level` reports Boxed, and the caller then dereferences an
     enum's raw word as a pointer. *)
  match qualify_ty ~type_defs ty with
  | March_tir.Tir.TCon (name, args) ->
    (match Hashtbl.find_opt type_defs name with
     | Some (March_tir.Tir.TDVariant _) ->
       (match variant_repr ~type_defs name args with
        | March_tir.Kind.Boxed -> false
        | _ -> true)
     | _ -> false)
  | _ -> false

(** The constructor numbering the next expression fragment will be compiled
    with — [ctx.loaded_tir_types] is exactly the `~types` prefix handed to it,
    and the numbering is order-sensitive, so it is derived from that list
    rather than from the (unordered) [global_type_defs] table.

    Recomputed per printed value: it is a walk over a few hundred type_defs,
    once, against a REPL round-trip that has already paid a clang invocation. *)
let ctor_tags_of ctx =
  let types = ctx.loaded_tir_types in
  March_tir.Llvm_toplevel.variant_ctor_tags
    ~collision_set:(March_tir.Collision_set.compute types) types

(* ── run_expr ──────────────────────────────────────────────────────── *)

(** Register user-declared types into [ctx.global_type_defs] so the heap
    pretty-printer can render user ADTs / records as [Ctor(...)] / [{f: v}]
    instead of [#<tag:N>]. *)
let register_type_defs ctx (types : March_tir.Tir.type_def list) =
  List.iter (fun td ->
    match td with
    | March_tir.Tir.TDVariant (name, _) ->
      Hashtbl.replace ctx.global_type_defs name td
    | March_tir.Tir.TDRecord (name, _) ->
      Hashtbl.replace ctx.global_type_defs name td
    | March_tir.Tir.TDClosure _ -> ()
  ) types

let type_def_name (td : March_tir.Tir.type_def) =
  match td with
  | March_tir.Tir.TDVariant (n, _) | March_tir.Tir.TDRecord (n, _)
  | March_tir.Tir.TDClosure (n, _) -> n

(** Register a user type declaration from the REPL so subsequent expressions
    can pretty-print values of that type AND construct them with the right
    constructor tags.  DType decls otherwise never reach the JIT — the REPL
    loop evaluates them in the tree-walking interpreter and sends only
    DFn/DLet/ReplExpr through run_decl/run_expr.

    Three registrations, all required:
    - [register_type_defs] feeds [ctx.global_type_defs], which the heap
      pretty-printer reads to turn a tag back into a constructor name.
    - [ctx.loaded_tir_types] is passed as the [~types] of every subsequent
      expression fragment, and codegen's [build_ctor_info] numbers constructor
      tags from exactly that list.  Without it the fragment's [ctor_entry]
      lookup misses and falls back to its `ce_tag = 0` default, so EVERY
      nullary constructor is allocated with tag 0 and prints as the type's
      first variant (`Green` and `Blue` both showing as `Red`).
    - [ctx.stdlib_decls] is the lowering context, so [lower_module] knows
      which type each bare constructor belongs to and emits the type-qualified
      "Color.Green" key that [ctor_info] is keyed by.

    Re-declaring a type at the prompt replaces the previous registration
    rather than appending: [build_ctor_info] is first-wins, so a stale entry
    would keep handing out the OLD variant numbering. *)
let register_user_type_decl ctx (d : March_ast.Ast.decl) =
  match d with
  | March_ast.Ast.DType (_, name, params, td, _)
  | March_ast.Ast.DAlwaysLinearType (_, _, name, params, td, _) ->
    (match March_tir.Lower.lower_type_def name params td with
     | Some td' ->
       register_type_defs ctx [td'];
       ctx.loaded_tir_types <-
         List.filter (fun t -> type_def_name t <> type_def_name td')
           ctx.loaded_tir_types
         @ [td'];
       ctx.stdlib_decls <-
         List.filter (fun (d0 : March_ast.Ast.decl) ->
           match d0 with
           | March_ast.Ast.DType (_, n, _, _, _)
           | March_ast.Ast.DAlwaysLinearType (_, _, n, _, _, _) ->
             n.March_ast.Ast.txt <> name.March_ast.Ast.txt
           | _ -> true) ctx.stdlib_decls
         @ [d]
     | None -> ())
  | _ -> ()

(** The typecheck this module runs before lowering a fragment found errors.
    Raised (never [Failure], which some REPL call sites treat as "the JIT
    could not compile this, evaluate it in the interpreter instead": a
    fragment that does not typecheck must not run anywhere). *)
exception Typecheck_failed of string

(** The type map of a fragment's typecheck, or [Typecheck_failed] with the
    rendered diagnostics. Every lowering entry point below goes through this:
    they used to bind `(_, type_map)` and lower regardless, so a fragment the
    typechecker rejected (a stdlib-only builtin such as `pid_of_int`, gated
    at name resolution) still compiled and ran when a caller had not checked
    it first (2026-09-24-dd-review-repl-not-stdlib-only-gated.md). *)
let checked_type_map ((errors, type_map) : March_errors.Errors.ctx * _) =
  (* Only the fragment's OWN errors count. A REPL fragment is parsed from a
     string with no file name, so its spans carry [""]; declarations the
     caller prepended from disk (the codegen harness hands the JIT modules
     with the whole stdlib inside, and never registers those files as the
     stdlib's) carry their path, and their Check 1b diagnostics are the
     stdlib's, which the driver discards too. *)
  let own =
    List.filter (fun (d : March_errors.Errors.diagnostic) ->
        d.severity = March_errors.Errors.Error && d.span.March_ast.Ast.file = "")
      (March_errors.Errors.sorted errors)
  in
  if own <> [] then
    raise (Typecheck_failed
             (String.concat "\n"
                (List.map (fun (d : March_errors.Errors.diagnostic) -> d.message) own)));
  type_map

(** Compile a :load-ed DMod's functions into the JIT dylib so ORC can resolve
    module-qualified names (e.g. Counter.create) in subsequent fragments.
    [tc_env] must be the type environment *before* the DMod was added (i.e.
    the env passed to check_decl that produced the DMod's type bindings).
    Silently ignores non-DMod decls. *)
let register_module_decl ctx ~tc_env (d : March_ast.Ast.decl) =
  match d with
  (* A preloaded file's declarations arrive flat, so its interfaces and
     impls come here on their own.  They only join the context: a later
     fragment that calls the method lowers the impl's body from there and
     compiles the specialisation its call site needs
     ([Lower.collect_iface_impls], the non-stdlib top-level case). *)
  | March_ast.Ast.DInterface _ | March_ast.Ast.DImpl _ ->
    ctx.stdlib_decls <- ctx.stdlib_decls @ [d]
  | March_ast.Ast.DMod _ ->
    (* Append to stdlib_context so subsequent REPL expression lowerings can
       find this module's type definitions and assign correct variant tags.
       Only AFTER this module is lowered: lowered with itself in the context,
       its own impls were registered from the context first (where a
       module-nested impl's body is not lowered), then skipped as already
       registered when the module itself came by, so `Hi$Mine.hi` was never
       compiled and every call to it was an ambiguous interface call. *)
    let context = ctx.stdlib_decls in
    ctx.stdlib_decls <- ctx.stdlib_decls @ [d];
    let s = March_ast.Ast.dummy_span in
    let m : March_ast.Ast.module_ = {
      March_ast.Ast.mod_name = { txt = "Repl"; span = s };
      mod_decls = [d]
    } in
    let errors = March_errors.Errors.create () in
    let env = { tc_env with March_typecheck.Typecheck.errors;
      (* Reset per-call — this env is reused across the whole REPL/JIT
         session, so without this [refs] would accumulate unboundedly
         across every fragment typed at the REPL (nothing reads it here);
         see [Typecheck_cache.derive]'s identical reset for the LSP's
         analogous reused env. *)
      refs = ref []; current_decl = ref "" } in
    (try
      let type_map = checked_type_map (March_typecheck.Typecheck.check_module_with_env env m) in
      let tir = lower_module ~type_map ~stdlib_context:context ~use_aliases:ctx.use_aliases
        ~context_types:ctx.loaded_tir_types m in
      register_type_defs ctx tir.March_tir.Tir.tm_types;
      ctx.loaded_tir_types <- ctx.loaded_tir_types @ tir.March_tir.Tir.tm_types;
      let (new_fns, extern_fns) = partition_fns ctx tir.March_tir.Tir.tm_fns in
      if new_fns <> [] then begin
        ignore (next_id ctx);
        let sw = fresh_wrap_state ctx in
        (* The session's types (which now end with this module's), as
           [run_expr]/[run_decl] emit with:
           constructor tags are assigned first-wins over this list, so a
           module emitted with only its own types numbered a stdlib type's
           constructors differently from the prelude that builds its values
           (a JsonStream `EvObjStart` built by the prelude never matched in
           the module's code). *)
        let ir = with_prior_fns ctx @@ fun () -> March_tir.Llvm_emit.emit_fns_fragment
          ~types:ctx.loaded_tir_types ~fns:new_fns ~extern_fns
          ~ffi_externs:tir.March_tir.Tir.tm_externs
          ~session_wraps:sw ~repl:true () in
        (try
          ignore (compile_fragment ctx ir);
          mark_compiled_fns ctx new_fns;
          commit_wraps ctx sw
        with Failure msg ->
          Printf.eprintf "jit: module compile failed: %s\n%!" msg)
      end
    with exn ->
      Printf.eprintf "jit: module registration failed: %s\n%!" (Printexc.to_string exn))
  | _ -> ()

(* ── Whole-program JIT (`march --jit file.march`) ───────────────────────── *)

(** LLVM rejects a duplicate `declare` of a symbol, and the REPL preamble
    declares [march_run_scheduler] / [march_remote_init] only CONDITIONALLY
    (see [Llvm_builtins]'s PDeclare table — the set emitted depends on which
    builtins the fragment actually uses).  So each entry-thunk declare is
    emitted only when the fragment does not already carry it. *)
let declare_if_absent (ir : string) (decl : string) : string =
  if contains_sub ir decl then "" else decl ^ "\n"

(** The full names of the types [decls] declares, as the TIR has them: bare at
    the top level, [A.B.T] in a nested module. *)
let declared_types (decls : March_ast.Ast.decl list) : string list =
  let rec walk prefix acc = function
    | March_ast.Ast.DType (_, n, _, _, _) | DAlwaysLinearType (_, _, n, _, _, _) ->
      (prefix ^ n.March_ast.Ast.txt) :: acc
    | DMod (n, _, inner, _) -> List.fold_left (walk (prefix ^ n.txt ^ ".")) acc inner
    | _ -> acc in
  List.fold_left (walk "") [] decls

(** The short name of a type that [decls], a program, declares twice or more
    and [stdlib] declares as a variant, if there is one.  The prelude is
    compiled, so its type keeps its layout and the program's types of that
    name cannot be told from it or from each other: [run_program] would run
    such a program wrong. *)
let doubly_shadowed_variant ~(stdlib : March_ast.Ast.decl list)
    (decls : March_ast.Ast.decl list) : string option =
  let short = March_tir.Collision_set.short_name in
  let twice =
    List.sort_uniq String.compare (declared_types decls) |> List.map short
    |> List.sort String.compare
    |> let rec dups = function
        | a :: (b :: _ as tl) -> if String.equal a b then a :: dups tl else dups tl
        | _ -> [] in dups in
  if twice = [] then None
  else begin
    let variants = Hashtbl.create 256 in
    let rec walk = function
      | March_ast.Ast.DType (_, n, _, TDVariant _, _)
      | DAlwaysLinearType (_, _, n, _, TDVariant _, _) -> Hashtbl.replace variants n.txt ()
      | DMod (_, _, inner, _) -> List.iter walk inner
      | _ -> () in
    List.iter walk stdlib;
    List.find_opt (fun n ->
        Hashtbl.mem variants n
        && not (List.mem n March_tir.Collision_set.builtin_adt_names)) twice
  end

(** Whole-program JIT: lower [m] (the user module only — the stdlib prelude is
    already compiled and recorded in [ctx.stdlib_decls] / [ctx.compiled_fns] by
    [precompile_stdlib]) and run its [main].

    Entry shape mirrors the NATIVE build's `@main` (lib/tir/llvm_toplevel.ml),
    not a bare call into the mangled `main`:

      march_remote_init(); march_spawn_main(thunk); march_run_scheduler()

    That matters for two independent reasons.  (1) [march_spawn_main]'s ABI is
    a 0-arg void function pointer, while the JIT'd `main` may return a value;
    the thunk drops it (and would pass a null for any parameter, though the
    checker rejects a `main` with parameters).  (2) a compiled
    `main` IS a green thread: running it on the host thread instead would leave
    the scheduler unstarted, so anything that spawns a task or blocks would
    deadlock rather than run.

    Like the native build, the process exit code does not carry `main`'s
    result: [march_spawn_main]'s void ABI drops it and native `@main` returns
    a hard 0. *)
let run_program ctx ~tc_env (m : March_ast.Ast.module_) : unit =
  (* Every type of the program is known here, so two of its modules may have
     a type of one name, as in a native build. *)
  March_tir.Collision_set.with_program ~prelude:ctx.loaded_tir_types
    (declared_types m.March_ast.Ast.mod_decls) @@ fun () ->
  (* The same check the driver ran: [check_module_with_env], the REPL's, does
     not bind the entry module's own types under its name.  `App.Shade(7)`
     written inside [App] then had an error for its type, and was built with
     another layout than the one its match read. *)
  let errors, type_map, _ = March_typecheck.Typecheck.check_module_full ~seed_env:tc_env m in
  let type_map = checked_type_map (errors, type_map) in
  (* A whole program: its `main` launches the authority (ocap phase 4). *)
  (* [with_prior_fns], as [run_expr] does: Mono routes `==` through an
     `Eq` impl the precompiled prelude holds (`Eq$Decimal.eq`) only when it
     can see that the prelude compiled it. *)
  let tir = with_prior_fns ctx (fun () ->
      lower_module ~type_map ~stdlib_context:ctx.stdlib_decls
        ~context_types:ctx.loaded_tir_types ~launch:true
        ~shadow_builtins:true m) in
  (* Prune functions unreachable from `main`, exactly as the ahead-of-time
     pipeline does immediately before LLVM emit (see [Dce.prune_unreachable]'s
     call in bin/main.ml).  This is a LINKABILITY requirement here, not an
     optimization, and it is what makes a whole-program --jit run link the same
     set of symbols the native build does.

     [Lower.lower_module] pulls in stdlib modules at MODULE granularity: the
     first qualified reference to `JsonStream.feed` lowers EVERY function in
     `stdlib/json_stream.march`, including `typed_events`, whose body calls the
     bare `from_json` that a `derive Json` is supposed to supply at the call
     site.  With no user `derive Json` in the program, `from_json` has no
     definition anywhere — the AOT build never noticed because DCE dropped
     `typed_events` before emit, while --jit emitted it and the JIT linker
     failed to materialize `_from_json`, taking down the whole module.

     Safe ONLY on this whole-program path: a `main` is present, so
     [root_names] roots reachability at it. The REPL's per-fragment paths
     ([run_expr]/[run_decl]) must NOT prune — a fragment has no `main`, and
     anything it defines may be called by a LATER fragment. *)
  let tir = March_tir.Dce.prune_unreachable tir in
  register_type_defs ctx tir.March_tir.Tir.tm_types;
  let all_types = ctx.loaded_tir_types @ tir.March_tir.Tir.tm_types in
  (* Same entry-point rule as [Llvm_emit.emit_module]: a bare `main` or a
     module-qualified `Mod.main`. *)
  let main_fn =
    match March_tir.Tir_names.entry_main_of_names
            (List.map (fun (f : March_tir.Tir.fn_def) -> f.March_tir.Tir.fn_name)
               tir.March_tir.Tir.tm_fns) with
    | None -> None
    | Some n ->
      List.find_opt (fun (f : March_tir.Tir.fn_def) -> f.March_tir.Tir.fn_name = n)
        tir.March_tir.Tir.tm_fns in
  match main_fn with
  | None ->
    (* A library module with no entry point: there is nothing to run.  Mirrors
       BOTH [Llvm_emit.emit_module]'s `| None ->` branch (which no-ops into
       a stub `@main` returning 0) and, decisively, the tree-walking
       interpreter, which prints nothing and exits 0 for such a file — a --jit
       run must not differ.  Deliberately detected HERE, before any IR
       emission, dlopen, or [march_spawn_main], so the no-main path costs
       nothing and can never half-start a scheduler. *)
    ()
  | Some main_fn ->
  let n = next_id ctx in
  (* A bare `main` MUST be renamed before it reaches [partition_fns].
     [mangle_extern "main"] is "march_main" — the native entry symbol — so
     [is_c_runtime_fn] classifies it as a C-runtime function and drops it from
     BOTH the define list and the declare list, leaving the entry thunk calling
     an undefined @march_main.  Renaming to a fragment-unique symbol also keeps
     the definition out of the way of the runtime .so's own symbols. *)
  let jit_main = Printf.sprintf "march_jit_user_main_%d" n in
  let all_fns =
    rename_top_fn_refs ~old_name:main_fn.March_tir.Tir.fn_name
      ~new_name:jit_main tir.March_tir.Tir.tm_fns in
  let (new_fns, extern_fns) = partition_fns ctx all_fns in
  let sw = fresh_wrap_state ctx in
  (* [~ffi_externs], as the module-load path passes them: without the
     program's own `extern` declarations its first call to one was an
     Unknown_callee ICE (the FFI shim itself is already loaded by [create]). *)
  let ir = with_prior_fns ctx @@ fun () -> March_tir.Llvm_emit.emit_fns_fragment
      ~types:all_types ~fns:new_fns ~extern_fns
      ~ffi_externs:tir.March_tir.Tir.tm_externs
      ~session_wraps:sw ~repl:true () in
  let mangled = March_tir.Llvm_emit.mangle_extern jit_main in
  (* No ctx here; the REPL never unboxes, so the empty table's spelling is
     exactly the REPL ctx's. *)
  let ret_ty = match main_fn.March_tir.Tir.fn_ret_ty with
    | March_tir.Tir.TUnit -> "void" | t -> March_tir.Kind.llvm_ty_of March_tir.Kind.empty t in
  let erased_args =
    String.concat ", "
      (List.map (fun (v : March_tir.Tir.var) ->
           let ty = March_tir.Kind.llvm_ty_of March_tir.Kind.empty v.March_tir.Tir.v_ty in
           (* Capability parameters are pointer-shaped; keep the fallback
              honest for any non-ptr parameter rather than emitting `null`
              against an integer type (an LLVM verifier error). *)
           if ty = "ptr" then ty ^ " null" else ty ^ " 0")
         main_fn.March_tir.Tir.fn_params) in
  let thunk = Printf.sprintf "march_jit_main_thunk_%d" n in
  let entry = Printf.sprintf "march_jit_program_%d" n in
  let ir =
    ir
    ^ "\n" ^ declare_if_absent ir "declare void @march_remote_init()"
    ^ declare_if_absent ir "declare void @march_run_scheduler()"
    ^ "declare void @march_spawn_main(ptr)\n"
    ^ Printf.sprintf
        "\ndefine private void @%s() {\nentry:\n  %scall %s @%s(%s)\n  ret void\n}\n"
        thunk
        (if ret_ty = "void" then "" else "%_r = ")
        ret_ty mangled erased_args
    ^ Printf.sprintf
        "\ndefine void @%s() {\nentry:\n\
        \  call void @march_remote_init()\n\
        \  call void @march_spawn_main(ptr @%s)\n\
        \  call void @march_run_scheduler()\n\
        \  ret void\n}\n" entry thunk in
  let handle = compile_fragment ctx ir in
  mark_compiled_fns ctx new_fns;
  commit_wraps ctx sw;
  ctx.loaded_tir_types <- all_types;
  let fptr = lookup_sym ctx handle entry in
  Jit.call_void_to_void fptr

(** [m] with the session's generic prompt fns ([poly_decls]) in front, minus
    any [m] declares itself. *)
let with_poly_decls ctx (m : March_ast.Ast.module_) : March_ast.Ast.module_ =
  let own = List.filter_map (function
      | March_ast.Ast.DFn (d, _) -> Some d.March_ast.Ast.fn_name.March_ast.Ast.txt
      | _ -> None) m.March_ast.Ast.mod_decls in
  let carried =
    List.filter_map (fun (n, d) -> if List.mem n own then None else Some d) ctx.poly_decls in
  if carried = [] then m else { m with mod_decls = carried @ m.mod_decls }

(** A name bound at the prompt shadows an earlier `use` that brought it in. *)
let unimport ctx name = Hashtbl.remove ctx.use_aliases name

let run_expr ctx ~tc_env m =
  let m = with_poly_decls ctx m in
  (* Typecheck and lower BEFORE advancing the counter so a failure leaves no gap. *)
  let repl_vars = List.map (fun (bare, _, _) -> bare) ctx.var_slots in
  let errors = March_errors.Errors.create () in
  let env = { tc_env with March_typecheck.Typecheck.errors;
      (* Reset per-call — this env is reused across the whole REPL/JIT
         session, so without this [refs] would accumulate unboundedly
         across every fragment typed at the REPL (nothing reads it here);
         see [Typecheck_cache.derive]'s identical reset for the LSP's
         analogous reused env. *)
      refs = ref []; current_decl = ref "" } in
  let type_map = checked_type_map (time_phase "typecheck"
    (fun () -> March_typecheck.Typecheck.check_module_with_env env m)) in
  let tir = time_phase "lower+mono+opt"
    (fun () -> with_prior_fns ctx (fun () ->
         lower_module ~type_map ~stdlib_context:ctx.stdlib_decls ~use_aliases:ctx.use_aliases
        ~context_types:ctx.loaded_tir_types ~repl_vars m)) in
  register_type_defs ctx tir.March_tir.Tir.tm_types;
  record_atom_lits tir.March_tir.Tir.tm_fns;
  let main_fn = match List.find_opt (fun (f : March_tir.Tir.fn_def) ->
    f.fn_name = "main") tir.March_tir.Tir.tm_fns with
  | Some f -> f
  | None -> failwith "run_expr: TIR pipeline produced no 'main' function"
  in
  let ret_ty = main_fn.fn_ret_ty in
  let support_fns = List.filter (fun (f : March_tir.Tir.fn_def) ->
    f.fn_name <> "main") tir.March_tir.Tir.tm_fns in
  let (new_fns, extern_fns) = partition_fns ctx support_fns in
  (* Allocate (or reuse) the "v" slot so store_as_slot writes the result there. *)
  let v_slot = match List.find_opt (fun (b, _, _) -> b = "v") ctx.var_slots with
    | Some (_, s, _) -> s
    | None -> alloc_slot ctx
  in
  (* Advance counter only when we are about to emit — keeps counter in sync with artifacts. *)
  let n = next_id ctx in
  let sw = fresh_wrap_state ctx in
  let ir = time_phase "emit_ir" (fun () -> with_prior_fns ctx @@ fun () ->
    March_tir.Llvm_emit.emit_repl_expr
      ~n ~ret_ty
      ~prev_slots:(prev_slots_of ctx)
      ~fns:new_fns
      ~extern_fns
      ~store_as_slot:(Some v_slot)
      (* As the shell's fragments
         (specs/progress/2026-10-08-shell-slot-and-drop-leaks.md): no slot
         increment, since Perceus treats a slot variable as borrowed in
         [main] and never releases one, so every input used to add a count
         to every heap binding; and the fragment's closure releases
         registered, so a capturing closure releases its captures. *)
      ~borrow_slots:true
      ~register_drops:true
      ~session_wraps:sw
      ~types:(ctx.loaded_tir_types @ tir.March_tir.Tir.tm_types)
      main_fn.fn_body) in
  let handle = time_phase "clang+dlopen"
    (fun () -> compile_fragment ctx ir) in
  mark_compiled_fns ctx new_fns;
  commit_wraps ctx sw;
  let sym_name = Printf.sprintf "repl_%d" n in
  let fptr = lookup_sym ctx handle sym_name in
  let result_str = match ret_ty with
    | March_tir.Tir.TInt ->
      let v = guarded_call `Word fptr in
      Int64.to_string v
    | March_tir.Tir.TFloat ->
      let v = Int64.float_of_bits (guarded_call `Float fptr) in
      Printf.sprintf "%g" v
    | March_tir.Tir.TBool ->
      let v = guarded_call `Word fptr in
      if v = 0L then "false" else "true"
    | March_tir.Tir.TUnit ->
      ignore (guarded_call `Void fptr);
      "()"
    | March_tir.Tir.TTuple [] ->
      (* Unit lowered as the empty tuple (`()`, a `Vault.set` result): the
         fragment returns a word (the scalar 0, tagged 1), which the generic
         small-word fallback below printed as `1`.  Call it for its effects
         and print the value. *)
      ignore (Int64.to_nativeint (guarded_call `Word fptr));
      "()"
    | March_tir.Tir.TCon ("Atom", []) ->
      pp_atom (Int64.to_nativeint (guarded_call `Word fptr))
    | March_tir.Tir.TVar _ ->
      (* Unresolved type var — try to recover the actual type.  Walk the fn body
         into the tail position, recursing through ELet, ESeq, and ECase branches.
         For an EAtom tail, prefer the variable's own v_ty (already concrete
         post-mono); fall back to global_tir_tys by name.  For scalar types read
         as int; for heap types call as ptr and pretty-print. *)
      let open March_tir.Tir in
      let rec find_retty body = match body with
        | EAtom (AVar v) ->
          (match v.v_ty with
           | TVar _ -> Hashtbl.find_opt ctx.global_tir_tys v.v_name
           | t -> Some t)
        | ESeq (_, e2) -> find_retty e2
        | ELet (_, _, e2) -> find_retty e2
        | ECase (_, branches, default) ->
          let cands = List.filter_map (fun (b : branch) -> find_retty b.br_body) branches in
          let cands = match default with
            | Some d -> (match find_retty d with Some t -> t :: cands | None -> cands)
            | None -> cands
          in
          (match cands with t :: _ -> Some t | [] -> None)
        | _ -> None
      in
      let stored_ty = find_retty main_fn.fn_body in
      (match stored_ty with
       | Some TBool ->
         let v = guarded_call `Word fptr in
         if v = 0L then "false" else "true"
       | Some TInt ->
         Int64.to_string (guarded_call `Word fptr)
       | Some ty ->
         let ptr = Int64.to_nativeint (guarded_call `Word fptr) in
         if is_raw_word_ty ~type_defs:ctx.global_type_defs ty then
           pp_heap_value ~type_defs:ctx.global_type_defs ~ctor_tags:(ctor_tags_of ctx) ty ptr
         else if ptr = Nativeint.zero then "null"
         else pp_heap_value ~type_defs:ctx.global_type_defs ~ctor_tags:(ctor_tags_of ctx) ty ptr
       | None ->
         (* No type information, as for a field of a record whose shape is
            known only at run time: an erased word, which says itself whether
            it is a tagged scalar or a heap value. *)
         pp_word ~type_defs:ctx.global_type_defs ~ctor_tags:(ctor_tags_of ctx)
           ~tagged:true ret_ty (Int64.to_nativeint (guarded_call `Word fptr)))
    | ty when is_raw_word_ty ~type_defs:ctx.global_type_defs ty ->
      (* Niche/newtype: the returned word IS the value (0 = nullary ctor),
         so neither the null check nor the small-integer fallback applies. *)
      pp_heap_value ~type_defs:ctx.global_type_defs ~ctor_tags:(ctor_tags_of ctx) ty
        (Int64.to_nativeint (guarded_call `Word fptr))
    | ty ->
      let ptr = Int64.to_nativeint (guarded_call `Word fptr) in
      if ptr = Nativeint.zero then "null"
      else
        let raw = Int64.of_nativeint ptr in
        if Int64.compare raw 0x100000000L < 0 && Int64.compare raw 0L >= 0 then
          Int64.to_string raw
        else
          pp_heap_value ~type_defs:ctx.global_type_defs ~ctor_tags:(ctor_tags_of ctx) ty ptr
  in
  (* Update the "v" slot entry (type may change with each expression). *)
  unimport ctx "v";
  ctx.var_slots <- ("v", v_slot, ret_ty) ::
    List.filter (fun (b, _, _) -> b <> "v") ctx.var_slots;
  Hashtbl.replace ctx.global_tir_tys "v" ret_ty;
  (ret_ty, result_str)

(** Distinguish fn vs let at the AST level, not TIR.
    [is_fn_decl] is true when the original REPL input was a DFn. *)
let run_decl ?source ctx ~tc_env ~is_fn_decl ~bind_name m =
  let declared = m in
  let m = with_poly_decls ctx m in
  (* Typecheck and lower BEFORE advancing the counter — failures leave no gap. *)
  let repl_vars = List.map (fun (bare, _, _) -> bare) ctx.var_slots in
  let errors = March_errors.Errors.create () in
  let env = { tc_env with March_typecheck.Typecheck.errors;
      (* Reset per-call — this env is reused across the whole REPL/JIT
         session, so without this [refs] would accumulate unboundedly
         across every fragment typed at the REPL (nothing reads it here);
         see [Typecheck_cache.derive]'s identical reset for the LSP's
         analogous reused env. *)
      refs = ref []; current_decl = ref "" } in
  let type_map = checked_type_map (March_typecheck.Typecheck.check_module_with_env env m) in
  (* [with_prior_fns]: the TIR verifier (when on) must see the functions
     earlier fragments compiled, exactly as the emitter does. *)
  let tir = with_prior_fns ctx (fun () ->
      lower_module ~type_map ~stdlib_context:ctx.stdlib_decls ~use_aliases:ctx.use_aliases
        ~context_types:ctx.loaded_tir_types ~repl_vars m) in
  register_type_defs ctx tir.March_tir.Tir.tm_types;
  let all_support_fns = List.filter (fun (f : March_tir.Tir.fn_def) ->
    f.fn_name <> "main") tir.March_tir.Tir.tm_fns in
  let (user_fns, extern_fns) = partition_fns ctx all_support_fns in
  if is_fn_decl then begin
    (* JIT context persists across :reset.  When the scroll system resends
       prior cells, the function is already compiled and its closure slot is
       still valid — skip recompilation entirely (helper lambdas may have new
       defun UIDs but the compiled closure is unchanged).  A REPLAY is
       recognized by its source fingerprint matching the recorded one; a genuine
       REDEFINITION (same name, different body) has a different fingerprint
       and must recompile and rebind the closure slot, matching interpreter-
       mode's Elixir-style rebinding.  A compiled name with NO fingerprint on
       record was compiled outside run_decl (stdlib prelude, :load): calls to
       those resolve as direct extern calls, not through a slot, so a
       redefinition could never take effect — keep the historical skip. *)
    let input = match source with Some text -> text | None -> Marshal.to_string m [] in
    let fingerprint = Digest.to_hex (Digest.string input) in
    let already_compiled = Hashtbl.mem ctx.compiled_fns bind_name in
    let is_replay =
      already_compiled &&
      (match Hashtbl.find_opt ctx.fn_fingerprints bind_name with
       | Some fp -> fp = fingerprint
       | None -> true)
    in
    if is_replay then ()
    else begin
    let is_redefinition = already_compiled in
    (* partition_fns classified the freshly lowered [bind_name] as extern
       (its OLD version is in compiled_fns); pull it back so the new body is
       defined in this fragment rather than declared. *)
    let (user_fns, extern_fns) =
      if is_redefinition then
        let (redef, ext) = List.partition
          (fun (f : March_tir.Tir.fn_def) -> f.fn_name = bind_name)
          extern_fns in
        (user_fns @ redef, ext)
      else (user_fns, extern_fns)
    in
    (* Emit a redefinition under a session-unique symbol: the earlier
       fragment already defined [bind_name], and the ORC backend's single
       JITDylib hard-errors on a duplicate definition (clang+dlopen would
       merely shadow ambiguously in the flat namespace).  Calls resolve
       through the closure SLOT, not the symbol, so only the slot binding
       below needs the bare name.  [ctx.counter] is monotonic and the
       primary emit below advances it, so successive redefinitions get
       distinct names. *)
    let emit_name =
      if is_redefinition then
        Printf.sprintf "%s$redef$%d" bind_name ctx.counter
      else bind_name
    in
    let user_fns =
      if is_redefinition then
        rename_top_fn_refs ~old_name:bind_name ~new_name:emit_name user_fns
      else user_fns
    in
    (* On redefinition, drop the OLD binding's slot from prev_slots: the
       emitter would otherwise emit a slot-loader `define @<bind_name>()`
       that collides with the original fragment's definition under ORC, and
       the new body must not silently resolve its own name to the old
       closure anyway (self-recursion was renamed to [emit_name] above). *)
    let prev_slots =
      List.filter (fun (si : March_tir.Llvm_emit.repl_slot_info) ->
        not (is_redefinition && si.rs_bare = bind_name))
        (prev_slots_of ctx)
    in
    let generic_decl =
      match List.find_opt (fun (f : March_tir.Tir.fn_def) -> f.fn_name = emit_name) user_fns,
            declared.March_ast.Ast.mod_decls with
      | None, [ (March_ast.Ast.DFn _ as d) ] -> Some d
      | _ -> None
    in
    match generic_decl with
    | Some d ->
      (* No body under the declared name: a generic fn, which a declaration
         alone never instantiates.  Keep the declaration for later fragments
         to instantiate ([with_poly_decls]) rather than bind another fn to
         the name: the fragment also carries lifted stdlib lambdas, and
         binding the first of them crashed the first call. *)
      ctx.poly_decls <-
        List.filter (fun (n, _) -> n <> bind_name) ctx.poly_decls @ [ (bind_name, d) ];
      Hashtbl.replace ctx.fn_fingerprints bind_name fingerprint
    | None ->
    let primary_fn =
      match List.find_opt (fun (f : March_tir.Tir.fn_def) ->
        f.fn_name = emit_name) user_fns with
      | Some f -> f
      | None -> failwith (Printf.sprintf "no compiled body for `%s`" bind_name)
    in
    let helper_fns = List.filter
      (fun (f : March_tir.Tir.fn_def) -> f.fn_name <> primary_fn.fn_name)
      user_fns in
    (* Emit the primary function, its helper lambdas, AND the closure-slot
       init in ONE fragment.  Helpers must share a module with each other
       (outer lambda creates inner lambda's closure) and with the PRIMARY:
       a lambda body may call the fn being defined (self-recursion through
       a lambda), so a helpers-only fragment loaded first carries a dangling
       reference to the primary's symbol — macOS dlopen binds eagerly and
       fails with "symbol not found in flat namespace" even though the
       primary's fragment would have been loaded right after.  ORC fails the
       same way: its single JITDylib cannot resolve a not-yet-defined symbol.
       One fragment therefore means one wrap state, committed once below. *)
    let pn = next_id ctx in
    let slot = alloc_slot ctx in
    let sw = fresh_wrap_state ctx in
    let ir = with_prior_fns ctx @@ fun () -> March_tir.Llvm_emit.emit_repl_fn_with_closure_slot
      ~n:pn ~bind_name ~dest_slot:slot ~prev_slots
      ~helper_fns ~extern_fns ~session_wraps:sw
      ~types:(ctx.loaded_tir_types @ tir.March_tir.Tir.tm_types)
      primary_fn in
    let handle = compile_fragment ctx ir in
    mark_compiled_fns ctx (primary_fn :: helper_fns);
    commit_wraps ctx sw;
    (* Record the declaration's fingerprint only after the fragment compiled
       and loaded — a failed compile must leave the previous state (and its
       fingerprint) intact so the user's retry recompiles cleanly, mirroring
       the mark_compiled_fns discipline. *)
    Hashtbl.replace ctx.fn_fingerprints bind_name fingerprint;
    unimport ctx bind_name;
    let init_name = Printf.sprintf "repl_%d_init" pn in
    let fptr = lookup_sym ctx handle init_name in
    Jit.call_void_to_void fptr;
    (* Register the slot so future fragments can load the closure as a value.
       The type is TFn (closures are heap pointers), which causes emit_prev_slot_bridges
       to emit inttoptr when loading the closure from the slot.  On a
       redefinition this REBINDS the bare name to the fresh slot holding the
       new closure — later fragments resolve calls through this binding, so
       they pick up the new body.  (The old slot keeps the old closure alive;
       one abandoned closure per redefinition, same shape as `let` rebinding.) *)
    ctx.var_slots <- (bind_name, slot, March_tir.Tir.TFn ([], March_tir.Tir.TUnit)) ::
      List.filter (fun (b, _, _) -> b <> bind_name) ctx.var_slots
    end (* not is_replay *)
  end else begin
    (* Let binding: compute value and store in a fresh slot. *)
    let main_fn = match List.find_opt (fun (f : March_tir.Tir.fn_def) ->
      f.fn_name = "main") tir.March_tir.Tir.tm_fns with
    | Some f -> f
    | None -> failwith "run_decl: TIR pipeline produced no 'main' function"
    in
    let slot = alloc_slot ctx in
    (* Advance counter only when about to emit. *)
    let n = next_id ctx in
    let sw = fresh_wrap_state ctx in
    let ir = with_prior_fns ctx @@ fun () -> March_tir.Llvm_emit.emit_repl_decl
      ~n ~name:bind_name
      ~val_ty:main_fn.fn_ret_ty
      ~dest_slot:slot
      ~prev_slots:(prev_slots_of ctx)
      ~fns:user_fns
      ~extern_fns
      ~borrow_slots:true      (* as [run_expr] *)
      ~register_drops:true
      ~session_wraps:sw
      ~types:(ctx.loaded_tir_types @ tir.March_tir.Tir.tm_types)
      main_fn.fn_body in
    let handle = compile_fragment ctx ir in
    mark_compiled_fns ctx user_fns;
    commit_wraps ctx sw;
    let init_name = Printf.sprintf "repl_%d_init" n in
    let fptr = lookup_sym ctx handle init_name in
    (* A panic leaves [bind_name] unbound, as the interpreter does. *)
    ignore (guarded_call `Void fptr);
    (* Register slot for future references to bind_name. *)
    unimport ctx bind_name;
    ctx.var_slots <- (bind_name, slot, main_fn.fn_ret_ty) ::
      List.filter (fun (b, _, _) -> b <> bind_name) ctx.var_slots;
    Hashtbl.replace ctx.global_tir_tys bind_name main_fn.fn_ret_ty
  end

(** Record a `use` typed at the prompt, as [Lower]'s [DUse] case records one
    in a whole program: a later fragment then lowers `twice` as `Foo.twice`.
    The typechecker has already accepted the import.  The modules it can name
    are the stdlib's and the ones loaded or typed since
    ([register_module_decl]). *)
let register_use ctx (ud : March_ast.Ast.use_decl) =
  let index = March_tir.Lower_imports.build_index ctx.stdlib_decls in
  List.iter (fun (short, target) -> Hashtbl.replace ctx.use_aliases short target)
    (March_tir.Lower_imports.imported index ud March_ast.Ast.dummy_span)

(** Fix the session's collision set to the one the prelude's types give,
    which is the set the prelude .so was compiled with (see
    [March_tir.Collision_set.frozen]): every later fragment then numbers and
    lays out the prelude's types as the prelude did, whatever same-named types
    the session adds. *)
let freeze_collisions ctx =
  March_tir.Collision_set.frozen :=
    Some (March_tir.Collision_set.compute_from ctx.loaded_tir_types)

(** Whether a cold start compiles the stdlib prelude optimized before the
    session starts (the old behaviour, and what [MARCH_JIT_PRELUDE_SYNC=1]
    asks for), or tiered: unoptimized for this session (about a third of the
    compile time) while an optimized build runs detached and fills the cache
    for later sessions.  Tiered by default: the first REPL or notebook on a
    new toolchain spent most of its start-up in this one compile. *)
let prelude_sync () =
  match Sys.getenv_opt "MARCH_JIT_PRELUDE_SYNC" with
  | Some ("" | "0") | None -> false
  | Some _ -> true

(** Pre-compile stdlib functions to a cached .so, keyed by a content hash
    of the stdlib source files.

    Two-tier cache in ~/.cache/march/:
      stdlib_prelude_<hash>.so    — compiled shared library
      stdlib_prelude_<hash>.names — newline-separated list of function names
      stdlib_prelude_<hash>.types — Marshal'd [Tir.type_def list], the exact
                                    `~types` list the .so was compiled with

    On cache hit: dlopen the .so, read function names from the .names file and
      type_defs from the .types file, mark all functions as compiled — NO TIR
      lowering needed.
    On cache miss: lower [stdlib_decls] to TIR, compile to a .so, write the
      .names and .types files, then dlopen.

    All three files are required for a hit; a missing or unreadable one falls
    through to the recompile branch.

    [content_hash] must be a hex string derived from the stdlib source content
    (see [stdlib_content_hash] in the caller).  Using source-level hashing
    avoids the expensive TIR-lowering step on every warm-cache startup.

    After this call, every stdlib TIR function is recorded in [ctx.compiled_fns]
    so subsequent [run_expr] / [run_decl] fragments don't re-emit them. *)
let precompile_stdlib ctx
    ~(content_hash : string)
    ~(stdlib_decls : March_ast.Ast.decl list)
    ~(type_map     : (March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t) =
  ignore type_map;
  (* Keep declarations for REPL inputs, but never lower their proof bodies. *)
  let stdlib_decls = March_desugar.Lemma_erase.blank_lemmas stdlib_decls in
  ctx.stdlib_decls <- stdlib_decls;
  let home = (try Sys.getenv "HOME" with Not_found -> ".") in
  let cache_dir = Filename.concat home ".cache/march" in
  (* Key the prelude cache on the COMPILER as well as the stdlib source.
     [content_hash] digests only stdlib_decls, so a compiler whose codegen
     changed while the stdlib text did not reuses the previous build's .so —
     and the prelude is ordinary compiled code, not data, so that is a
     mismatched-codegen hazard rather than a stale-but-valid cache.  Hit
     twice while fixing the mutual-TCO gap below: a compiler that emitted the
     combined dispatch function happily loaded a cached prelude that did NOT,
     and json_stream went on dying at exit 138 as if the fix had not landed.

     Identity comes from the executable's size + mtime, not [Digest.file]:
     the binary is ~15 MB and this runs on every --jit/REPL startup, so
     hashing it would put a file read of that size on the warm path to save
     nothing this cheaper key does not already catch (any rebuild rewrites
     the file and moves its mtime). *)
  let compiler_id =
    (try
       let st = Unix.stat Sys.executable_name in
       Printf.sprintf "%d:%.0f" st.Unix.st_size st.Unix.st_mtime
     with _ -> "unknown") in
  (* And on the runtime .so the prelude links against.  Its file name carries
     the runtime sources' hash ([Toolchain.ensure_runtime_so] names it
     libmarch_runtime_<hash16>.so).  On macOS the prelude .so records that
     path, so after a runtime-only edit (compiler binary unchanged) a prelude
     keyed without it bound its runtime calls to the OLD runtime .so, loaded
     next to the new one: two copies of every runtime global and
     thread-local in one process (the authority slot was the one seen).
     specs/progress/2026-12-15-jit-prelude-cache-ignores-runtime-so.md *)
  let runtime_id = Filename.basename ctx.runtime_so in
  let short_hash =
    String.sub
      (Digest.to_hex
         (Digest.string (content_hash ^ "|" ^ compiler_id ^ "|" ^ runtime_id)))
      0 16 in
  (* The `ty1` generation tag marks "this cache entry has a .types companion".
     [compiler_id] above already makes a pre-change compiler's blobs
     unreachable to this one (any rebuild moves the executable's size/mtime),
     but the generation tag states the format dependency explicitly rather
     than leaving it to that side effect — the .types file is Marshal'd
     [Tir.type_def list], and reading an old blob under a new shape is the
     failure mode this repo has been bitten by before.  Bump it whenever the
     companion-file set or its encoding changes. *)
  let prefix = "stdlib_prelude_O1_tln2_ty1_" in
  let so_path    = Filename.concat cache_dir (prefix ^ short_hash ^ ".so") in
  let names_path = Filename.concat cache_dir (prefix ^ short_hash ^ ".names") in
  (* Marshal'd [March_tir.Tir.type_def list] — exactly the `~types` list the
     .so was compiled with.  Constructor tags are numbered from this list by
     [Llvm_emit]'s [build_ctor_info] (first-wins, order-sensitive), so every
     later expression fragment must be handed the SAME list in the SAME order
     or its constructors get tags that disagree with the compiled prelude. *)
  let types_path = Filename.concat cache_dir (prefix ^ short_hash ^ ".types") in
  (* ── Cache hit path ───────────────────────────────────────────────────── *)
  (* [loaded] records whether the cached .so was ACTUALLY adopted.  A failed
     load must fall through to the compile branch below, which is what this
     function's own "recompiling" message has always promised.

     It used to promise it without doing it: the load lived in the `then` arm
     of an if/else, so an exception was caught, reported, and then simply fell
     out of the whole conditional with [ctx.compiled_fns] still EMPTY.  That
     is not a slow path, it is a miscompiling one.  With no prelude adopted,
     every stdlib module reaches the fragment through [Lower]'s lazy
     [_ensure_module_lowered] hook, which re-reads the module WITHOUT a
     type_map and so gives every function all-`TVar "_"` signatures.  Callers
     and callees then disagree about representation — measured on
     `JsonStream.is_ws`, emitted as `ptr -> ptr` returning a TAGGED immediate
     while its call site in `JsonStream.free_byte` loaded a heap tag from the
     result — i.e. a load from address 0x9, tagged `false` plus the 8-byte tag
     offset.  Exit 139 out of the scheduler's fault handler, no diagnostic.

     This path is reached routinely, not rarely: on macOS the cached runtime
     .so is built at a `<name>.<pid>.tmp` path and renamed into place, so its
     LC_ID_DYLIB still names the temp file, and the prelude .so linked against
     it records that now-nonexistent path.  Every session after the one that
     built it therefore fails to dlopen the prelude.  Fixing THAT belongs with
     the runtime-.so builder (bin/main.ml) and only costs the cache hit;
     falling through correctly is what keeps the miss safe. *)
  let loaded = ref false in
  if Sys.file_exists so_path && Sys.file_exists names_path
     && Sys.file_exists types_path then begin
    (try
      (* Read the type_defs BEFORE adopting anything: a missing or unreadable
         .types file must fall through to the recompile branch, not leave us
         with a prelude whose constructor numbering nothing else can see. *)
      let cached_types : March_tir.Tir.type_def list =
        let ic = open_in_bin types_path in
        Fun.protect ~finally:(fun () -> close_in_noerr ic)
          (fun () -> Marshal.from_channel ic) in
      let handle = Jit.dlopen so_path in
      loaded := true;
      (* Hand stdlib's type_defs to both consumers of constructor numbering:
         [ctx.loaded_tir_types] is the `~types` prefix of every subsequent
         expression fragment (codegen), and [ctx.global_type_defs] is what the
         heap pretty-printer reads to turn a tag back into a ctor name.
         Without this the warm-cache path — the common one — never lowers
         stdlib to TIR at all, so a fragment mentioning `Http.Post` misses in
         [ctor_entry] and takes its `ce_tag = 0` default: every stdlib
         constructor is BUILT with tag 0 and every [match] arm COMPARED
         against 0, so the first arm always wins.  A wrong answer, not just a
         wrong rendering. *)
      register_type_defs ctx cached_types;
      ctx.loaded_tir_types <- cached_types @ ctx.loaded_tir_types;
      freeze_collisions ctx;
      ctx.handles <- handle :: ctx.handles;
      (* Read function names and mark as compiled.  (The file once ended
         with a "lambda_counter=N" sentinel for the global defun counter;
         names are structural now, so a stale line of that shape is ignored.)
         Use Fun.protect to guarantee close_in even on malformed lines. *)
      let ic = open_in names_path in
      Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
        try while true do
          let line = String.trim (input_line ic) in
          if String.length line > 15 && String.sub line 0 15 = "lambda_counter=" then ()
          else if line <> "" then
            Hashtbl.replace ctx.compiled_fns line ()
        done with End_of_file -> ())
    with exn ->
      (* Drop anything a partial load recorded, so the recompile below starts
         from a clean slate rather than a half-populated compiled_fns that
         would send some prelude functions to `extern` with no definition. *)
      loaded := false;
      Hashtbl.reset ctx.compiled_fns;
      (* Same reasoning for the type_defs a partial load may have registered:
         the recompile below installs its own list, and two copies would make
         [build_ctor_info]'s first-wins numbering depend on which came first. *)
      ctx.loaded_tir_types <- [];
      Hashtbl.reset ctx.global_type_defs;
      Printf.eprintf "march JIT: stdlib cache load failed (%s), recompiling\n%!"
        (Printexc.to_string exn))
  end;
  if not !loaded then begin
    (* ── Cache miss: lower stdlib to TIR, compile, cache ─────────────────── *)
    (* Ensure cache directory exists — first run or non-standard XDG layout. *)
    (try Unix.mkdir cache_dir 0o755
     with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
    let s = March_ast.Ast.dummy_span in
    let stdlib_mod : March_ast.Ast.module_ =
      { March_ast.Ast.mod_name = { txt = "StdlibPrelude"; span = s };
        mod_decls = stdlib_decls } in
    (try
      let (_, type_map_stdlib) = March_typecheck.Typecheck.check_module stdlib_mod in
      let tir = lower_module ~type_map:type_map_stdlib ~fragment:false stdlib_mod in

      let stdlib_fns = List.filter
        (fun (f : March_tir.Tir.fn_def) ->
          not (is_c_runtime_fn f.fn_name) &&
          not (Hashtbl.mem ctx.compiled_fns f.fn_name))
        tir.March_tir.Tir.tm_fns in
      if stdlib_fns <> [] then begin
        let sw = fresh_wrap_state ctx in
        let ir = with_prior_fns ctx @@ fun () -> March_tir.Llvm_emit.emit_fns_fragment
          ~types:tir.March_tir.Tir.tm_types ~fns:stdlib_fns
          ~session_wraps:sw ~repl:true () in
        let n = next_id ctx in
        (* Tiered compile (see [prelude_sync] below): the optimized build
           runs after this process may have exited, so its input lives in
           the cache dir, not the per-process tmp dir. *)
        let sync = prelude_sync () in
        let ll_path =
          if sync then Filename.concat ctx.tmp_dir (Printf.sprintf "stdlib_prelude_%d.ll" n)
          else Printf.sprintf "%s.%d.ll" so_path (Unix.getpid ()) in
        let oc = open_out ll_path in
        output_string oc ir;
        close_out oc;
        (* Compile to a pid-suffixed temp and rename into place below: the
           cache dir is shared across concurrent sessions, and dlopen of a
           half-written .so crashes or hangs the reader. *)
        let so_tmp = Printf.sprintf "%s.%d.tmp" so_path (Unix.getpid ()) in
        (* Link the prelude against the runtime .so explicitly so its calls into
           the runtime (e.g. Path.is_absolute -> String.starts_with ->
           march_string_starts_with, and every string-literal construction via
           march_string_lit_static) bind TWO-LEVEL to that dylib rather than via
           macOS flat-namespace -undefined dynamic_lookup, which macOS 15's dyld
           resolves WRONG for the short-literal path (specs/todos JIT miscompile).
           dynamic_lookup stays for any symbol not defined in the runtime .so. *)
        (* -install_name: clang otherwise stamps LC_ID_DYLIB with so_tmp — the
           pid-suffixed path this is BUILT at, which ceases to exist the moment
           the rename below publishes the .so.  Harmless for our own dlopen
           (we pass an absolute path), but it is exactly the bug that made the
           RUNTIME .so unusable as a link dependency across sessions; don't
           reintroduce it here. *)
        (* -Xlinker rather than -Wl,: clang splits -Wl, arguments on commas,
           which would tear a cache path containing one into bogus flags. *)
        let install_name_for path =
          if is_macos ()
          then Printf.sprintf " -Xlinker -install_name -Xlinker %s"
                 (Filename.quote path)
          else "" in
        (* Synchronous: the optimized build, published to the cache below.
           Tiered: an unoptimized build in this session's tmp dir, about a
           third of the compile time, used by this session only. *)
        let session_so =
          if sync then so_tmp
          else Filename.concat ctx.tmp_dir "stdlib_prelude_session.so" in
        let opt_level = if sync then "-O1" else "-O0" in
        let cmd = Printf.sprintf "%s -shared -fPIC %s%s%s%s -o %s %s 2>&1"
          ctx.clang opt_level ctx.undef_flag ctx.rt_link
          (install_name_for (if sync then so_path else session_so))
          (Filename.quote session_so) (Filename.quote ll_path) in
        (* The optimized build for later sessions, detached so it outlives
           this one: compile, publish the .so atomically, remove its input.
           A lock file (stale after 10 minutes) keeps concurrent cold
           sessions from each starting one. *)
        let start_optimized_build () =
          let lock = so_path ^ ".building" in
          let fresh_lock =
            try Unix.time () -. (Unix.stat lock).Unix.st_mtime < 600.
            with Unix.Unix_error _ -> false in
          if fresh_lock then (try Sys.remove ll_path with _ -> ())
          else begin
            (try close_out (open_out lock) with Sys_error _ -> ());
            let q = Filename.quote in
            let script = Printf.sprintf
              "( %s -shared -fPIC -O1%s%s%s -o %s %s && mv -f %s %s ; rm -f %s %s %s ) >/dev/null 2>&1 &"
              ctx.clang ctx.undef_flag ctx.rt_link (install_name_for so_path)
              (q so_tmp) (q ll_path) (q so_tmp) (q so_path) (q ll_path) (q so_tmp) (q lock) in
            (try
               let pid = Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; script |]
                   Unix.stdin Unix.stdout Unix.stderr in
               ignore (Unix.waitpid [] pid)
             with Unix.Unix_error _ -> (try Sys.remove ll_path with _ -> ()))
          end in
        let ic = Unix.open_process_in cmd in
        let errbuf = Buffer.create 256 in
        (try while true do Buffer.add_char errbuf (input_char ic) done
         with End_of_file -> ());
        (match Unix.close_process_in ic with
         | Unix.WEXITED 0 ->
           (* .ll no longer needed once clang succeeded, unless the
              optimized build still has to read it. *)
           if sync then (try Sys.remove ll_path with _ -> ());
           (* Write companion names file: one function name per line.
              Written to a temp and renamed BEFORE the .so is renamed: the
              cache-hit check requires both files, so publishing the .so
              last guarantees no reader ever pairs it with a partial
              .names file. *)
           (try
             let names_tmp =
               Printf.sprintf "%s.%d.tmp" names_path (Unix.getpid ()) in
             let nc = open_out names_tmp in
             Fun.protect ~finally:(fun () -> close_out_noerr nc) (fun () ->
               List.iter (fun (f : March_tir.Tir.fn_def) ->
                 output_string nc (f.fn_name ^ "\n")) stdlib_fns);
             Sys.rename names_tmp names_path
           with _ -> ());
           (* Companion .types: the `~types` list this .so was compiled with,
              so a warm-cache session can hand the identical list (identical
              ORDER — [build_ctor_info] is first-wins) to its expression
              fragments and to the pretty-printer.  Published before the .so
              for the same reason .names is: the hit path requires all three
              files, so renaming the .so last means no reader ever pairs it
              with a partial companion. *)
           (try
             let types_tmp =
               Printf.sprintf "%s.%d.tmp" types_path (Unix.getpid ()) in
             let tc = open_out_bin types_tmp in
             Fun.protect ~finally:(fun () -> close_out_noerr tc) (fun () ->
               Marshal.to_channel tc tir.March_tir.Tir.tm_types []);
             Sys.rename types_tmp types_path
           with _ -> ());
           (* Publish the .so atomically; fall back to loading the temp
              directly if the rename is refused. *)
           let load_path =
             if sync then
               (try Sys.rename so_tmp so_path; so_path
                with Sys_error _ -> so_tmp)
             else begin
               start_optimized_build ();
               session_so
             end in
           (* Only mark functions as compiled if the .so was actually loaded.
              If we mark them before dlopen, future fragments would declare them
              as extern and then fail at link time with "symbol not found". *)
           (try
             let handle = Jit.dlopen load_path in
             ctx.handles <- handle :: ctx.handles;
             List.iter (fun (f : March_tir.Tir.fn_def) ->
               Hashtbl.replace ctx.compiled_fns f.fn_name ()
             ) stdlib_fns;
             (* Mirror of the cache-hit path: the cold path lowered stdlib to
                TIR but was dropping [tm_types] on the floor once the fragment
                was emitted, so a COLD session mis-tagged stdlib constructors
                exactly like a warm one.  Register the same list the .so was
                compiled with, in the same order. *)
             register_type_defs ctx tir.March_tir.Tir.tm_types;
             ctx.loaded_tir_types <-
               tir.March_tir.Tir.tm_types @ ctx.loaded_tir_types;
             freeze_collisions ctx;
             commit_wraps ctx sw
           with exn ->
             Printf.eprintf "march JIT: stdlib .so dlopen failed (%s)\n%!"
               (Printexc.to_string exn))
         | _ ->
           (try Sys.remove so_tmp with _ -> ());
           (try Sys.remove ll_path with _ -> ());
           Printf.eprintf "march JIT: stdlib precompile failed:\n%s\n%!"
             (Buffer.contents errbuf))
      end
    with exn ->
      Printf.eprintf "march JIT: stdlib lower/typecheck failed (%s)\n%!"
        (Printexc.to_string exn))
  end

let cleanup ctx =
  March_tir.Collision_set.frozen := None;
  (* Dispose this session's LLJIT (if it ever created one — clang mode and
     JIT-less tests leave it [None]) BEFORE closing the dl handles, so JIT'd
     code is torn down while the runtime/prelude .sos it references are still
     mapped.  LLVMOrcDisposeLLJIT frees all code produced by [add_ir]; that is
     exactly the right lifetime here, since a session's fragments must die with
     the session — the same contract dlclose gives the clang path.  [cleanup]
     is terminal for a ctx (all callers drop it immediately: bin/main.ml's
     Fun.protect finallys, test/test_codegen.ml's protect-and-reraise pairs,
     test/test_helpers.ml), so the disposed handle can never be reused; clear
     it anyway to make a double [cleanup] a no-op rather than a double free. *)
  List.iter (fun f -> try Jit.call_void_to_void f with _ -> ()) ctx.atom_drops;
  ctx.atom_drops <- [];
  (match ctx.orc with
   | Some j -> (try Jit_orc.dispose j with _ -> ())
   | None -> ());
  ctx.orc <- None;
  List.iter (fun h -> try Jit.dlclose h with _ -> ()) ctx.handles;
  if Sys.getenv_opt "MARCH_KEEP_LL" <> None then ()
  else begin
    (* Remove tmp_dir contents.  Never raise: cleanup runs inside exception
       handlers, and a Sys_error here (dir already gone) would mask the
       original exception. *)
    (try
       Array.iter (fun f ->
         try Sys.remove (Filename.concat ctx.tmp_dir f) with _ -> ()
       ) (Sys.readdir ctx.tmp_dir)
     with _ -> ());
    (try Unix.rmdir ctx.tmp_dir with _ -> ())
  end

(* ── Shell fragments (R6 of specs/plans/2026-09-28-observe-recon-shell-plan.md)
   ──────────────────────────────────────────────────────────────────────────

   The remote shell compiles each input on the operator's machine into a
   self-contained fragment .so that a running node dlopens and runs
   (runtime/march_shell.c).  It reuses the REPL's fragment pipeline with three
   differences:

   - No prelude.  Nothing is "already compiled": every March function the
     input reaches (stdlib or app) is emitted into the fragment, lowered with
     the PROGRAM's type map (the one the node was built from), so each body is
     typed exactly as the node's.  The REPL's old miscompile came from
     lowering stdlib without a type map; this never does.
   - Nothing is loaded here.  The fragment is compiled to a .so for the node;
     runtime symbols stay undefined and bind to the node's runtime at dlopen.
     Every March symbol except the entry is made local, so the fragment's
     copies can never be interposed by (or interpose) the node's.
   - Slots live on the node.  A session's `let`s and its pre-bound caps are
     slots in the range the node handed it (march_repl_set/get there). *)

let create_shell ?(clang = "clang") () =
  let tmp_dir = Filename.concat (Filename.get_temp_dir_name ())
      ("march_shell." ^ string_of_int (Unix.getpid ())) in
  (try Unix.mkdir tmp_dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  { runtime_so = ""; clang; tmp_dir; undef_flag = ""; rt_link = "";
    counter = 0; var_slots = []; next_slot = 0; handles = []; atom_drops = [];
    compiled_fns = Hashtbl.create 1; use_aliases = Hashtbl.create 1; poly_decls = []; wrap_defined = Hashtbl.create 1;
    fn_fingerprints = Hashtbl.create 1; global_tir_tys = Hashtbl.create 16;
    global_type_defs = Hashtbl.create 16; stdlib_decls = [];
    loaded_tir_types = []; orc = None; shell_prog = None }

let shell_set_slot_base ctx base = ctx.next_slot <- base

(** Bind [name] to a fresh slot of TIR type [ty] for later inputs. *)
let shell_bind_slot ctx ~name ~(ty : March_tir.Tir.ty) : int =
  let k = alloc_slot ctx in
  ctx.var_slots <- (name, k, ty) :: List.filter (fun (b, _, _) -> b <> name) ctx.var_slots;
  Hashtbl.replace ctx.global_tir_tys name ty;
  k

(** Bind [name] to the existing [slot] (a `let` whose value an init fragment
    already stored there), dropping any other binding of that slot. *)
let shell_name_slot ctx ~name ~slot ~(ty : March_tir.Tir.ty) =
  ctx.var_slots <- (name, slot, ty)
                   :: List.filter (fun (b, k, _) -> b <> name && k <> slot) ctx.var_slots;
  Hashtbl.replace ctx.global_tir_tys name ty

type shell_fragment = {
  sf_so    : string;               (** path of the compiled .so *)
  sf_entry : string;               (** its one exported symbol *)
  sf_ret   : March_tir.Tir.ty;     (** the entry's return type *)
  sf_caps  : string list;          (** the capabilities its code uses, sorted *)
  sf_skew  : string list;          (** with [~force]: the differing declarations it
                                       reaches (it is read-only); else [] *)
}

(** The shell fragment's function.  It is `main` because monomorphisation
    keeps `main` as a root even when its type is polymorphic (a `let` of
    `Actor.pid_from_int(..)` : `Pid(a)`), as the REPL relies on.  The
    program's own top-level `main` is therefore left out of the declarations
    a fragment is lowered against ([shell_program_decls]); no input can call
    it anyway. *)
let shell_entry_fn = "main"

let shell_program_decls (decls : March_ast.Ast.decl list) =
  List.filter (function
      | March_ast.Ast.DFn (d, _) -> d.March_ast.Ast.fn_name.March_ast.Ast.txt <> "main"
      | _ -> true) decls

(** Lower the program for the shell, once per session (see [shell_compile]).
    The shell calls it at session start, so no input pays for it. *)
let shell_program_lowered ctx ~program_name ~program_decls ~program_type_map =
  match ctx.shell_prog with
  | Some sp -> sp
  | None ->
    (* Named as the program's entry module, whose members the node's build
       emits bare.  File "" (an input's), so no declaration counts as the
       entry file's: the shell lowers no builtin shadows. *)
    let program = { March_ast.Ast.mod_name =
                      { March_ast.Ast.txt = program_name;
                        span = { March_ast.Ast.dummy_span with file = "" } };
                    mod_decls = shell_program_decls program_decls } in
    (* Not a copy: the typechecker adds each input's spans to this table. *)
    let type_map = program_type_map in
    let tir = time_phase "lower-program" (fun () ->
        let tir = March_tir.Lower.lower_module ~type_map ~shadow_builtins:false
            ~resumable:true program in
        March_tir.Trmc.transform_module tir) in
    let sp = { sp_tir = tir; sp_type_map = type_map } in
    ctx.shell_prog <- Some sp;
    sp

let shell_lower_program ctx ~program_name ~program_decls ~program_type_map =
  ignore (shell_program_lowered ctx ~program_name ~program_decls ~program_type_map)

(** Compile one shell input (already wrapped as a module whose
    [shell_entry_fn] is the input) against the program.  [store_as] stores the result in that slot
    and makes the entry return nothing useful (an init fragment); otherwise
    the entry returns the value of [main] (a String: the caller wraps the
    input in its renderer).  Raises [Typecheck_failed] / [Failure]. *)
(* ── In-process fragment emission ────────────────────────────────────────
   `clang -shared -O1 -x ir` costs ~90 ms per input on macOS and ~46 ms on
   Linux, almost all of it fixed cost: two process starts (driver + cc1-in-
   process + linker), the driver itself, and its link step.  Instead the
   shell emits the object in-process (Jit_emit: parse, `default<O1>`, object
   for the node's triple) and runs the linker directly, with exactly the argv
   `clang -###` reports for the same link — so the export list, version
   script, -Bsymbolic, undefined-symbol allowance, platform version and libs
   are clang's own.  MARCH_SHELL_CLANG=1 forces the old path; it is also the
   fallback whenever libLLVM, the node's backend, or the link probe is
   unavailable. *)

let shell_force_clang () =
  match Sys.getenv_opt "MARCH_SHELL_CLANG" with
  | Some ("" | "0") | None -> false
  | Some _ -> true

(** The node triple, LLVM backend and CPU to emit in-process for, or [None]
    to compile with clang. *)
let shell_inprocess_target (triple : string option) : (string * string) option =
  if shell_force_clang () then None
  else match triple with
    | Some t when t <> "" && t <> "unknown" ->
      (match Jit_emit.target_of_triple t with
       | Some (arch, cpu) when Jit_emit.available ~arch -> Some (t, cpu)
       | _ -> None)
    | _ -> None

(* Replace every occurrence of [sub] in [s] by [by]. *)
let replace_all (s : string) ~(sub : string) ~(by : string) : string =
  let n = String.length sub in
  if n = 0 then s else begin
    let b = Buffer.create (String.length s) in
    let i = ref 0 in
    while !i < String.length s do
      if !i + n <= String.length s && String.sub s !i n = sub then
        (Buffer.add_string b by; i := !i + n)
      else (Buffer.add_char b s.[!i]; incr i)
    done;
    Buffer.contents b
  end

(* The arguments of one `clang -###` job line: each is double-quoted, with
   backslash, double quote and dollar backslash-escaped (llvm::sys::printArg). *)
let parse_hash_job (line : string) : string list =
  let args = ref [] and cur = Buffer.create 64 in
  let n = String.length line in
  let i = ref 0 in
  while !i < n do
    if line.[!i] = '"' then begin
      Buffer.clear cur;
      incr i;
      while !i < n && line.[!i] <> '"' do
        if line.[!i] = '\\' && !i + 1 < n then (Buffer.add_char cur line.[!i + 1]; i := !i + 2)
        else (Buffer.add_char cur line.[!i]; incr i)
      done;
      args := Buffer.contents cur :: !args;
      incr i
    end else incr i
  done;
  List.rev !args

(* Link templates by (clang, target flags): built once per process. *)
let shell_link_cache : (string, (obj:string -> so:string -> entry:string -> map:string
                                  -> string array) option) Hashtbl.t =
  Hashtbl.create 2

(** The linker argv clang would run to link one object into a fragment .so,
    as a function of the object, output, entry and version-script paths.
    Found by running `clang -### ... probe.o -o probe.so <exports>` once and
    substituting the probe names; [None] if clang does not report exactly
    one job. *)
let shell_link_argv ctx ~target_flags
    ~(export_flags : entry:string -> map:string -> string) =
  let key = ctx.clang ^ "\000" ^ target_flags in
  match Hashtbl.find_opt shell_link_cache key with
  | Some t -> t
  | None ->
    let t = time_phase "link-probe" (fun () ->
        try
          let p = Filename.concat ctx.tmp_dir "march_link_probe" in
          let p_obj = p ^ ".o" and p_so = p ^ ".so" and p_map = p ^ ".map"
          and p_entry = "march_link_probe_entry" in
          (* clang -### checks that its inputs exist. *)
          close_out (open_out p_obj);
          let out = p ^ ".hash" in
          let cmd = Printf.sprintf "%s -###%s -shared -fPIC %s -o %s%s > %s 2>&1"
              ctx.clang target_flags (Filename.quote p_obj) (Filename.quote p_so)
              (export_flags ~entry:p_entry ~map:p_map) (Filename.quote out) in
          if Sys.command cmd <> 0 then None
          else begin
            let jobs =
              In_channel.with_open_text out In_channel.input_all
              |> String.split_on_char '\n'
              |> List.filter (fun l -> String.length l > 1 && l.[0] = ' ' && l.[1] = '"') in
            match jobs with
            | [ job ] ->
              let args = parse_hash_job job in
              if args = [] || not (List.mem p_obj args) then None
              else Some (fun ~obj ~so ~entry ~map ->
                  Array.of_list (List.map (fun a ->
                      a |> replace_all ~sub:p_obj ~by:obj
                        |> replace_all ~sub:p_so ~by:so
                        |> replace_all ~sub:p_map ~by:map
                        |> replace_all ~sub:p_entry ~by:entry) args))
            | _ -> None
          end
        with _ -> None) in
    Hashtbl.replace shell_link_cache key t;
    t

(* Run [argv] directly (no shell), stdout and stderr to [log]; its exit
   code, or 127 if it could not be started. *)
let run_argv (argv : string array) ~(log : string) : int =
  try
    let fd = Unix.openfile log [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC; Unix.O_CLOEXEC] 0o644 in
    let pid = Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
        Unix.create_process argv.(0) argv Unix.stdin fd fd) in
    let rec wait () =
      match Unix.waitpid [] pid with
      | _, Unix.WEXITED c -> c
      | _, _ -> 128
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait () in
    wait ()
  with _ -> 127

(** The clang flags that select the NODE's platform ([triple], from its
    HELLO), as [(target_is_mac, flags)].  Compiling for another platform is
    often necessary: a Linux node cannot load a Mach-O.  From macOS to
    Linux the system clang cross-compiles with lld; a fragment links
    against nothing (every runtime symbol binds at the node's dlopen), so
    no target libc or sysroot is needed.

    The triple is NOT trusted: HELLO is unauthenticated and these flags go
    on a [Sys.command] line.  A triple [Jit_emit.triple_ok] rejects is a
    [Failure] here, before any command runs, and the value is quoted as
    well, so the command builder is safe whatever the caller checked. *)
let shell_target_flags ~(triple : string option) : bool * string =
  (match triple with
   | Some t when t <> "" && t <> "unknown" && not (Jit_emit.triple_ok t) ->
     failwith (Printf.sprintf
                 "shell: the node's target triple is not a valid triple (%S); refusing to compile"
                 t)
   | _ -> ());
  let target_is_mac = match triple with
    | Some t -> contains_sub t "apple" || contains_sub t "darwin"
    | None -> is_macos () in
  if target_is_mac && not (is_macos ()) then
    failwith "shell: this node runs macOS; its fragments must be compiled on macOS";
  let flags = match triple with
    | Some t when t <> "" && t <> "unknown" ->
      Printf.sprintf " --target=%s%s" (Filename.quote t)
        (if (not target_is_mac) && is_macos () then " -fuse-ld=lld -nostdlib" else "")
    | _ -> "" in
  (target_is_mac, flags)

let shell_compile ?triple ?ident ?(force = false) ctx ~tc_env ~(program_name : string)
    ~(program_decls : March_ast.Ast.decl list)
    ~(program_type_map : (March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t)
    ?store_as (m : March_ast.Ast.module_) : shell_fragment =  let repl_vars = List.map (fun (bare, _, _) -> bare) ctx.var_slots in
  let errors = March_errors.Errors.create () in
  let env = { tc_env with March_typecheck.Typecheck.errors;
              refs = ref []; current_decl = ref "" } in
  let input_map =
    checked_type_map (time_phase "typecheck"
      (fun () -> March_typecheck.Typecheck.check_module_with_env env m)) in
  (* The program is lowered ONCE per session, through the full path the
     native build uses (imports, aliases, actors and externs of every module,
     a library on MARCH_LIB_PATH included), and kept resumable; each input
     is then lowered on top of it with [Lower.lower_more].  The REPL's lazy
     per-module lowering cannot do this: it re-reads stdlib files from disk
     and ignores `import`, so a library like Depot (`import Encode`, then a
     bare `encode(..)`) did not lower.  Lowering the whole program again for
     every input cost ~200-270 ms for a Depot-sized one. *)
  (* The typechecker writes the input's types into the session's own table,
     [program_type_map] (it is [tc_env]'s, ~120k entries), which lowering
     reads too; when it is a different table, the input's own spans (file
     "") are merged in.  Copying the whole table cost ~10 ms an input. *)
  let sp = shell_program_lowered ctx ~program_name ~program_decls ~program_type_map in
  if input_map != sp.sp_type_map then
    Hashtbl.iter (fun (k : March_ast.Ast.span) v ->
        if k.file = "" then Hashtbl.replace sp.sp_type_map k v) input_map;
  (* An input's self-qualified `DepotNode.pg` is stripped to `pg`, as the
     entry's own desugar does (typechecking accepted both spellings). *)
  let decls = March_desugar.Desugar.strip_entry_self_qual
      ~members_of:program_decls program_name m.March_ast.Ast.mod_decls in
  let input_fns = time_phase "lower" (fun () ->
      let fns, types = March_tir.Lower.lower_more decls in
      let fns = (March_tir.Trmc.transform_module
                   { sp.sp_tir with March_tir.Tir.tm_fns = fns }).March_tir.Tir.tm_fns in
      (* Library fns this input lowered first belong to the program from now
         on: a later input reaching them finds them already lowered.  Empty
         under `--compile`'s program, which declares every stdlib and
         MARCH_LIB_PATH module itself; kept for a module it does not. *)
      let mine, lib = List.partition (fun (f : March_tir.Tir.fn_def) ->
          f.fn_name = shell_entry_fn) fns in
      if lib <> [] || types <> [] then
        sp.sp_tir <- { sp.sp_tir with
                       tm_fns = sp.sp_tir.tm_fns @ lib;
                       tm_types = sp.sp_tir.tm_types @ types };
      mine) in
  let iface_methods = March_tir.Lower.get_iface_methods () in
  let tir = { sp.sp_tir with March_tir.Tir.tm_fns = sp.sp_tir.tm_fns @ input_fns } in
  (* Keep only what the input's `main` can reach before mono, which
     otherwise specialises the whole program for every input.  An interface
     method call names no impl until mono picks one, so every impl is a root. *)
  let tir = time_phase "prune-pre" (fun () ->
      let impls = Hashtbl.fold (fun _ rows acc -> List.map snd rows @ acc)
          iface_methods [] in
      let pruned = March_tir.Dce.prune_unreachable ~roots:[ shell_entry_fn ]
          { tir with March_tir.Tir.tm_exports = impls } in
      { pruned with March_tir.Tir.tm_exports = [] }) in
  let pre =
      let tir = time_phase "mono" (fun () -> March_tir.Mono.monomorphize ~iface_methods tir) in
      let tir = time_phase "defun" (fun () -> March_tir.Defun.defunctionalize tir) in
      time_phase "prune" (fun () -> March_tir.Dce.prune_unreachable ~roots:[ shell_entry_fn ] tir) in
  register_type_defs ctx pre.March_tir.Tir.tm_types;
  if Sys.getenv_opt "MARCH_SHELL_DEBUG" <> None then
    List.iter (fun (f : March_tir.Tir.fn_def) ->
        Printf.eprintf "[shell] fn %s\n%!" f.fn_name) pre.March_tir.Tir.tm_fns;
  (* R5.4: refuse an input whose code differs from the node's build (see
     shell_ident.ml), before paying for clang.  Over everything the input
     reaches, including what it will call on the node rather than copy.
     With [force], differing code (not a type's definition or constructor
     tags) is let through here and the input must then prove read-only
     ([skewed]). *)
  let refuse ?(extra = []) head diffs =
    let shown = List.filteri (fun i _ -> i < 8) diffs in
    let more = List.length diffs - List.length shown in
    failwith (String.concat "\n  "
      (head :: shown
       @ (if more > 0 then [ Printf.sprintf "... and %d more" more ] else [])
       @ extra)) in
  let differs_head = "this input reaches code that differs from the node's build:" in
  let skewed =
    match ident with
    | Some c ->
      let p = time_phase "ident" @@ fun () ->
        Shell_ident.fragment_skew_parts c ~types:pre.March_tir.Tir.tm_types
          (List.filter (fun (f : March_tir.Tir.fn_def) -> not (is_c_runtime_fn f.fn_name))
             pre.March_tir.Tir.tm_fns) in
      (match p.Shell_ident.sk_decls, p.Shell_ident.sk_types @ p.Shell_ident.sk_tags with
       | [], [] -> []
       | decls, [] when force -> decls
       | decls, layout ->
         refuse differs_head (List.sort compare (decls @ layout))
           ~extra:(if force && layout <> [] then
                     [ "(--shell-force never overrides a differing type or constructor numbering)" ]
                   else []))
    | None -> [] in
  let n = next_id ctx in
  let entry = Printf.sprintf "repl_%d" n in
  (* The functions this fragment calls on the node instead of carrying (see
     [Shell_ident]'s "calling the node's own functions").  None without the
     node's table, or with MARCH_SHELL_NO_LINK set, or for a forced skewed
     input: that one runs this checkout's copy of everything it reaches (a
     differing function must not be swapped for the node's), and its
     read-only check reads the emitted code's symbols, which must then be
     all of it. *)
  let node = match ident with
    | Some (c : Shell_ident.check)
      when skewed = [] && Sys.getenv_opt "MARCH_SHELL_NO_LINK" = None -> Some c.node
    | _ -> None in
  (* An init fragment storing a heap value also registers its release for
     the slot (see [build]); a scalar slot has none. *)
  let slot_drop =
    match store_as, List.find_opt (fun (f : March_tir.Tir.fn_def) ->
        f.fn_name = shell_entry_fn) pre.March_tir.Tir.tm_fns with
    | Some _, Some f when March_tir.Llvm_repl.slot_holds_heap_ref f.fn_ret_ty ->
      Some ("shell_slot_drop", f.fn_ret_ty)
    | _ -> None in
  (* Lower RC and emit with [linked] declared rather than defined; the node's
     parameter modes decide RC at the fragment's calls to them. *)
  let build (linked : March_tir.Tir.fn_def list) =
    let is_linked name = List.exists (fun (f : March_tir.Tir.fn_def) -> f.fn_name = name) linked in
    let tir = { pre with March_tir.Tir.tm_fns =
                           List.filter (fun (f : March_tir.Tir.fn_def) -> not (is_linked f.fn_name))
                             pre.March_tir.Tir.tm_fns } in
    let tir = March_tir.Dce.prune_unreachable ~roots:[ shell_entry_fn ] tir in
    let tir = time_phase "rc" (fun () ->
        (* Known calls first, as the native build does before Perceus
           (Contract_pipeline): a local closure only ever called
           (`List.filter`'s `go`) becomes a direct call of its apply
           function, the shape [Drop.run] recognises as owning its
           captures.  Without it the closure stayed a `call_ptr` callee, its
           environment was judged to borrow the predicate it captured, and
           nothing released the predicate: one closure per call. *)
        let tir = if March_tir.Pass_switch.on "known-call-pre"
          then March_tir.Known_call.run ~changed:(ref false) tir else tir in
        let k_table = March_tir.Kind.of_module ~unboxing:false tir in
        let borrow_map = March_tir.Borrow.infer_module ~k_table tir in
        let borrow_map = match node with
          | None -> borrow_map
          | Some t ->
            List.fold_left (fun bm (f : March_tir.Tir.fn_def) ->
                match Shell_ident.node_modes t f.fn_name with
                | Some modes -> March_tir.Borrow.StringMap.add f.fn_name modes bm
                | None -> bm) borrow_map linked in
        let tir = March_tir.Perceus.perceus ~repl:true ~repl_vars ~k_table ~borrow_map tir in
        (* An init fragment's release for the value it stores in its slot,
           which the node runs when the session ends.  Added after Perceus
           as a bare [dec_rc] of its parameter, so [Drop.run] below makes it
           the type's deep drop. *)
        let tir = match slot_drop with
          | None -> tir
          | Some (name, ty) ->
            let x = { March_tir.Tir.v_name = "x"; v_ty = ty; v_lin = March_tir.Tir.Unr } in
            let f = { March_tir.Tir.fn_name = name; fn_params = [ x ]; fn_ret_ty = March_tir.Tir.TUnit;
                      fn_body = March_tir.Tir.ESeq (March_tir.Tir.EDecRC (March_tir.Tir.AVar x),
                                                    March_tir.Tir.ETuple []);
                      fn_kind = March_tir.Tir.FnNormal } in
            { tir with March_tir.Tir.tm_fns = tir.March_tir.Tir.tm_fns @ [ f ] } in
        (* Deep drops, as the native pipeline (Contract_pipeline) runs after
           Perceus: without them a [dec_rc] of a list, record or variant the
           code does not take apart freed its top cell and orphaned the rest
           (specs/progress/2026-10-08-shell-slot-and-drop-leaks.md). *)
        let tir = March_tir.Drop.run ~k_table ~borrow_map tir in
        (* Drop.run also makes a release for every actor and closure type of
           the program, which nothing in a fragment calls (more than 80 of a
           100-function fragment); the native build prunes them the same way. *)
        let prune roots =
          let m = March_tir.Dce.prune_unreachable
              { tir with March_tir.Tir.tm_exports = tir.March_tir.Tir.tm_exports @ roots } in
          { m with March_tir.Tir.tm_exports = tir.March_tir.Tir.tm_exports } in
        let slot_roots = match slot_drop with Some (d, _) -> [ d ] | None -> [] in
        (* ...keeping the releases the fragment registers for the closures
           and actors it allocates (Llvm_repl.emit_repl_expr ~register_drops). *)
        let registered =
          List.sort_uniq String.compare
            (List.map snd (March_tir.Llvm_toplevel.closure_drop_wants (prune slot_roots))) in
        let tir = prune (slot_roots @ registered) in
        March_tir.Escape.escape_analysis ~k_table tir) in
    let main_fn = match List.find_opt (fun (f : March_tir.Tir.fn_def) ->
        f.fn_name = shell_entry_fn) tir.March_tir.Tir.tm_fns with
      | Some f -> f
      | None -> failwith ("shell: the TIR pipeline produced no '" ^ shell_entry_fn ^ "' function") in
    let fns = List.filter (fun (f : March_tir.Tir.fn_def) ->
        f.fn_name <> shell_entry_fn && not (is_c_runtime_fn f.fn_name)) tir.March_tir.Tir.tm_fns in
    let sw = fresh_wrap_state ctx in
    (* The capabilities are those of the C symbols the emitted code calls, as
       for a binary's cap markers (llvm_toplevel.ml): a fragment carries
       every body it runs, so this covers what it reaches through program and
       library code, not only the caps the input names.  A function it calls
       on the node is not emitted here, so its caps are added below. *)
    March_tir.Llvm_builtins.reset_called_syms ();
    let ir = time_phase "emit_ir" (fun () ->
        March_tir.Llvm_emit.emit_repl_expr
          ~n ~ret_ty:main_fn.fn_ret_ty
          ~prev_slots:(prev_slots_of ctx)
          ~fns ~extern_fns:linked
          ~store_as_slot:store_as
          ~borrow_slots:true
          ~register_drops:true
          ?slot_drop_fn:(Option.map fst slot_drop)
          ~session_wraps:sw
          (* The program's types, in the node build's order: [combined] is
             lowered from the same declarations in the same order (colliding
             type names take tags from a counter over this list). *)
          ~types:tir.March_tir.Tir.tm_types
          main_fn.fn_body) in
    (ir, main_fn, March_tir.Llvm_builtins.called_c_symbols (), fns) in
  (* Link what the node has; drop any whose declared signature turns out not
     to be the node's, and build again.  Each round links fewer, so this
     ends, at worst with nothing linked. *)
  let rec link_loop linked =
    let (ir, main_fn, syms, fns) = build linked in
    match node with
    | None -> (ir, main_fn, syms, linked, fns)
    | Some t ->
      let declared = Shell_ident.signatures ~declares:true ir in
      let mismatched = List.filter (fun (f : March_tir.Tir.fn_def) ->
          match List.assoc_opt f.fn_name declared, Hashtbl.find_opt t.Shell_ident.fns f.fn_name with
          | Some mine, Some (theirs, _) -> mine <> theirs
          | None, _ -> false     (* not called after all: harmless *)
          | Some _, None -> true) linked in
      if mismatched = [] then (ir, main_fn, syms, linked, fns)
      else begin
        if Sys.getenv_opt "MARCH_SHELL_DEBUG" <> None then
          List.iter (fun (f : March_tir.Tir.fn_def) ->
              Printf.eprintf "[shell] not linking %s: signature %s here, %s on the node\n%!"
                f.fn_name
                (Option.value ~default:"?" (List.assoc_opt f.fn_name declared))
                (match Hashtbl.find_opt t.Shell_ident.fns f.fn_name with
                 | Some (sg, _) -> sg | None -> "?")) mismatched;
        link_loop (List.filter (fun f -> not (List.memq f mismatched)) linked)
      end in
  let initial = match node with
    | Some t -> Shell_ident.linkable t
                  (List.filter (fun (f : March_tir.Tir.fn_def) -> f.fn_name <> shell_entry_fn)
                     pre.March_tir.Tir.tm_fns)
    | None -> [] in
  let (ir, main_fn, syms, linked, emitted) = link_loop initial in
  (* An actor of the program's own runs the NODE's handlers: a fragment that
     spawns one calls the node's `<Actor>_spawn` (kept and offered by a shell
     node's build, bin/main.ml), so the actor is dispatched through its
     hot-reload slot, answers inspect with the node's renderer, and is
     upgraded by a deploy like every other instance.  A fragment carrying
     its own copy of the handlers would spawn an actor running the shell's
     code for ever (fragments are never unloaded), which no deploy reaches:
     refuse it rather than run it.  The stdlib's actors have no slot and are
     not affected. *)
  (match List.filter (fun (f : March_tir.Tir.fn_def) ->
       March_tir.Hot_reload.is_slot_actor_dispatch f.fn_name) emitted with
   | [] -> ()
   | f :: _ ->
     let sfx = March_tir.Tir_names.actor_dispatch_suffix in
     let actor = String.sub f.fn_name 0 (String.length f.fn_name - String.length sfx) in
     failwith (Printf.sprintf
       "this input spawns actor %s, but cannot call the node's %s%s (a node \
        built by an older compiler, or MARCH_SHELL_NO_LINK set); a copy would \
        run this input's handlers instead of the node's"
       actor actor March_tir.Tir_names.actor_spawn_suffix));
  if Sys.getenv_opt "MARCH_SHELL_DEBUG" <> None || Sys.getenv_opt "MARCH_SHELL_LINK_REPORT" <> None then
    Printf.eprintf "[shell] calls %d node function%s%s\n%!" (List.length linked)
      (if List.length linked = 1 then "" else "s")
      (if linked = [] then "" else
         ": " ^ String.concat ", " (List.map (fun (f : March_tir.Tir.fn_def) -> f.fn_name) linked));
  (* A function called on the node instead of copied is not emitted here, so
     its caps (and those of everything it reaches) come from the names its
     copy refers to, as cap attribution reads TIR before it is optimised.
     Taken over the whole self-contained reach set, whatever was linked, so
     linking can only add caps to the declaration, never drop one. *)
  let reached_caps = time_phase "caps" @@ fun () ->
    if linked = [] then []
    else
      List.concat_map (fun (f : March_tir.Tir.fn_def) ->
          March_tir.Dce.StringSet.elements (March_tir.Dce.free_vars f.fn_body)
          @ March_tir.Dce.StringSet.elements (March_tir.Dce.called_fns f.fn_body))
        pre.March_tir.Tir.tm_fns
      |> List.filter_map March_tir.Cap_attrib.cap_of_call in
  (* Proof capabilities (Actor.Debug, Actor.Introspect, ...) are held, not
     called: no runtime symbol carries them, so neither set above sees them,
     and a policy without Actor.Debug let `Actor.inspect_state(debug, ...)`
     run.  A Cap value only reaches code by being passed down from the
     input's pre-bound roots (or a session binding holding one), so every
     `Cap(C)` in the type of a parameter or a let-bound variable of the code
     the input reaches is declared.  This can over-declare (refuse more),
     never under-declare what the input holds. *)
  let proof_caps =
    let acc = Hashtbl.create 8 in
    let rec of_ty (t : March_tir.Tir.ty) =
      match t with
      (* `Cap(IO)` is a retired value (ocap phase 7b): no input can hold
         one, and `root_cap` is refused by the checker. *)
      | March_tir.Tir.TCon ("Cap", [ March_tir.Tir.TCon ("IO", []) ]) -> ()
      | March_tir.Tir.TCon ("Cap", [ March_tir.Tir.TCon (c, []) ]) -> Hashtbl.replace acc c ()
      | March_tir.Tir.TCon (_, args) -> List.iter of_ty args
      | March_tir.Tir.TTuple ts -> List.iter of_ty ts
      | March_tir.Tir.TRecord fs -> List.iter (fun (_, t) -> of_ty t) fs
      | March_tir.Tir.TFn (ps, r) -> List.iter of_ty ps; of_ty r
      | March_tir.Tir.TPtr t -> of_ty t
      | March_tir.Tir.TInt | March_tir.Tir.TFloat | March_tir.Tir.TBool
      | March_tir.Tir.TString | March_tir.Tir.TUnit | March_tir.Tir.TVar _ -> () in
    let rec of_expr (e : March_tir.Tir.expr) =
      match e with
      | March_tir.Tir.ELet (v, rhs, body) -> of_ty v.v_ty; of_expr rhs; of_expr body
      | March_tir.Tir.ELetRec (fds, body) -> List.iter of_fn fds; of_expr body
      | March_tir.Tir.ECase (_, branches, default) ->
        List.iter (fun (b : March_tir.Tir.branch) ->
            List.iter (fun (v : March_tir.Tir.var) -> of_ty v.v_ty) b.br_vars;
            of_expr b.br_body) branches;
        Option.iter of_expr default
      | March_tir.Tir.ESeq (a, b) -> of_expr a; of_expr b
      | _ -> ()
    and of_fn (f : March_tir.Tir.fn_def) =
      List.iter (fun (v : March_tir.Tir.var) -> of_ty v.v_ty) f.fn_params;
      of_expr f.fn_body in
    List.iter of_fn pre.March_tir.Tir.tm_fns;
    Hashtbl.fold (fun c () l -> c :: l) acc [] in
  let caps =
    (List.filter_map March_caps.Cap_symbols.cap_of_symbol syms @ reached_caps @ proof_caps)
    |> List.sort_uniq String.compare in
  (* --shell-force: a skewed input runs only if it is read-only
     ([Shell_ident.not_read_only]); nothing was linked, so [syms] is every C
     symbol its code calls. *)
  if skewed <> [] then begin
    (* A closure kept by an earlier input's `let` has its code in that
       input's fragment, where these symbols cannot see it: a forced input
       may not use such a binding. *)
    let referenced = List.fold_left (fun acc (f : March_tir.Tir.fn_def) ->
        March_tir.Dce.StringSet.union acc
          (List.fold_left (fun s (v : March_tir.Tir.var) ->
               March_tir.Dce.StringSet.remove v.v_name s)
              (March_tir.Dce.free_vars f.fn_body) f.fn_params))
        March_tir.Dce.StringSet.empty pre.March_tir.Tir.tm_fns in
    if Sys.getenv_opt "MARCH_SHELL_DEBUG" <> None then
      Printf.eprintf "[shell] forced input calls: %s\n%!" (String.concat " " (List.sort compare syms));
    let closure_lets = List.filter_map (fun (name, _, ty) ->
        if March_tir.Dce.StringSet.mem name referenced
        && Shell_ident.may_hold_closure ~types:pre.March_tir.Tir.tm_types ty
        then Some name else None) ctx.var_slots in
    match Shell_ident.not_read_only ~caps ~syms ~closure_lets
            ~fns:(List.map (fun (f : March_tir.Tir.fn_def) -> f.fn_name) pre.March_tir.Tir.tm_fns) () with
    | [] -> ()
    | why ->
      refuse differs_head skewed
        ~extra:("--shell-force runs such an input only when it is read-only, and this one is not:"
                :: List.map (fun w -> "  " ^ w) why)
  end;
  (* The node checks this against the signed `caps:` after loading the
     fragment (runtime/march_shell.c), so a fragment cannot run under a
     narrower declaration than its own code. *)
  let manifest = String.concat "\n" caps in
  let ir = ir ^ Printf.sprintf
      "\n@__march_cap_manifest = constant [%d x i8] c\"%s\\00\"\n"
      (String.length manifest + 1)
      (String.concat "" (List.map (fun c ->
           if c = '\n' then "\\0A" else String.make 1 c)
           (List.of_seq (String.to_seq manifest)))) in
  let base = Filename.concat ctx.tmp_dir (Printf.sprintf "shell_%d" n) in
  let ll = base ^ ".ll" and so = base ^ ".so" in
  let oc = open_out ll in
  output_string oc ir;
  close_out oc;
  (* Compile for the NODE's platform ([triple], from its HELLO); see
     [shell_target_flags]. *)
  let target_is_mac, target_flags = shell_target_flags ~triple in
  (* Export the entry only: every other symbol is local, so references inside
     the fragment bind to the fragment's own copies. *)
  let export_flags ~entry ~map =
    if target_is_mac then
      Printf.sprintf " -undefined dynamic_lookup -Wl,-exported_symbol,_%s \
                      -Wl,-exported_symbol,___march_cap_manifest" entry
    else begin
      let oc = open_out map in
      Printf.fprintf oc "{ global: %s; __march_cap_manifest; local: *; };\n" entry;
      close_out oc;
      Printf.sprintf " -Wl,--version-script=%s -Wl,-Bsymbolic" (Filename.quote map)
    end in
  let log = base ^ ".clang.log" in
  let via_clang () =
    let cmd = Printf.sprintf "%s%s -shared -fPIC -O1 -Wno-override-module -x ir %s -o %s%s > %s 2>&1"
        ctx.clang target_flags (Filename.quote ll) (Filename.quote so)
        (export_flags ~entry ~map:(base ^ ".map")) (Filename.quote log) in
    let rc = time_phase "clang" (fun () -> Sys.command cmd) in
    if rc <> 0 then begin
      let msg = try In_channel.with_open_text log In_channel.input_all with _ -> "" in
      failwith ("shell: clang failed:\n" ^ msg)
    end in
  (match shell_inprocess_target triple with
   | None -> via_clang ()
   | Some (t, cpu) ->
     (* Emit the object in-process, then run only the linker clang would
        have run (see [shell_link_argv]).  Any failure falls back to the
        full clang command, which then reports the real diagnostic. *)
     let obj = base ^ ".o" in
     let linked =
       match time_phase "emit-obj" (fun () ->
           Jit_emit.emit_object ~ir ~triple:t ~cpu ~out:obj) with
       | Error msg -> Error ("emit: " ^ msg)
       | Ok () ->
         match shell_link_argv ctx ~target_flags ~export_flags with
         | None -> Error "no link command from `clang -###`"
         | Some tmpl ->
           let argv = tmpl ~obj ~so ~entry ~map:(base ^ ".map") in
           (* [export_flags] writes the ELF version script as a side effect;
              the template was made against a probe path, so write the real
              one here. *)
           if not target_is_mac then ignore (export_flags ~entry ~map:(base ^ ".map"));
           let rc = time_phase "link" (fun () -> run_argv argv ~log) in
           if rc = 0 then Ok ()
           else Error ("link failed: "
                       ^ (try In_channel.with_open_text log In_channel.input_all
                          with _ -> "")) in
     match linked with
     | Ok () -> ()
     | Error why ->
       if profile_enabled then
         Printf.eprintf "[jit-prof] in-process emit fell back to clang: %s\n%!" why;
       via_clang ());
  { sf_so = so; sf_entry = entry; sf_ret = main_fn.fn_ret_ty; sf_caps = caps; sf_skew = skewed }
