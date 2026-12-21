(** Top-level (whole-function / whole-module) LLVM emission: [emit_fn],
    constructor-table setup ([build_ctor_info]), and [emit_module] — the
    module-level assembly pass (HCR name-table setup, extern/main/test/WASM
    entry emission).

    Wave 3 Task 7 (chunk 2) split: moved verbatim out of [llvm_emit.ml] —
    same discipline as the Wave 3 Task 5/6 splits ([Llvm_eq]/[Llvm_data]/
    [Llvm_case]/[Llvm_calls]/[Llvm_tco]): whole-definition moves, no
    behavior change, fully-qualified references (this file, like
    llvm_emit.ml, uses no [open]).

    De-cycling: [emit_fn] and [emit_module] both need [Llvm_emit.emit_expr]
    (the core recursive expression emitter, which stays in [llvm_emit.ml] —
    it is the one piece explicitly excluded from this split per the task
    brief). Since [llvm_emit.ml] is the orchestrator that in turn calls
    [emit_module] from this module, a direct reference the other way would
    cycle; both functions instead take [~emit_expr] as a labeled callback
    parameter, exactly the pattern [Llvm_case.emit_case] (Task 5) and
    [Llvm_tco.emit_mutual_tco_group] (Task 6) already established.

    [target_config] (the compilation-target variant) and its two small
    consumers [is_wasm_target]/[target_triple], plus the thin [emit_preamble]
    wrapper over [Llvm_builtins.emit_preamble], move here too: [emit_module]
    is their one real consumer with a cross-module reference (the only other
    reader, [emit_preamble] itself, moves alongside them) — same "pure
    primitive, real non-llvm_emit.ml consumer" promotion criterion Task 6
    used for [llvm_ret_ty]/[emit_reduction_check]. [llvm_emit.ml] re-exports
    the type and all of these bare, preserving the "target_config /
    target_triple / is_wasm_target / emit_preamble are part of llvm_emit.ml's
    public API" contract from the outside — external callers
    (bin/main.ml, lib/jit/repl_jit.ml, test/) reference them only as
    [Llvm_emit.target_config] / [Llvm_emit.Native] / etc., never
    [Llvm_toplevel.*], so the re-export is the only thing that matters for
    API stability. *)

(** Target architecture for native/cross builds. *)
type arch = X86_64 | Arm64

(** Compilation target. *)
type target_config =
  | Native          (** Host-native binary (arm64-apple-macosx, x86_64-linux, etc.) *)
  | LinuxGnu of { arch : arch; glibc_min : string }
      (** Cross target: dynamic glibc Linux, e.g. x86_64-unknown-linux-gnu *)
  | Wasm64Wasi      (** wasm64-wasi — 8-byte pointers, WASI preview *)
  | Wasm32Wasi      (** wasm32-wasi — 4-byte pointers, WASI preview *)
  | Wasm32Unknown   (** wasm32-unknown-unknown — browser, no WASI *)
  | Js              (** ES module output — no LLVM, no clang *)

(** [--pin-main]: emit `march_spawn_main_pinned` instead of `march_spawn_main`,
    so the compiled program pins `main` to scheduler 0 (the process main
    thread) on its own account rather than depending on MARCH_PIN_MAIN being
    set in the environment -- which a double-clickable GUI app cannot rely on.

    A ref rather than a [ctx] field because the entry point is emitted from a
    module-level buffer walk that does not carry one, and because bin/main.ml
    must also read it for the CAS tag: the choice changes the emitted binary,
    so a non-pinned cached artifact must never satisfy a --pin-main build. *)
let pin_main = ref false

(* ── --debug-info: function-granularity DWARF + !march.provenance ─────────
   (specs/plans/incremental-codegen-cas-plan.md §7, A2).  Off by default and
   driver-set, so the emitted text is byte-identical to before when off; the
   REPL never sets it.  Per-module state below is reset by [emit_module].

   Metadata id layout (no other metadata is emitted anywhere in lib/tir):
     !0 DICompileUnit  !1/!2 module flags  !3 DIFile (module)  !4/!5 fn type
     !6.. interned DIFiles, then per function a pair: !N = DISubprogram,
     !N+1 = DILocation(scope: !N).  [attach_call_dbg] relies on the pair. *)
let debug_info = ref false
let dbg_next_id = ref 6
let dbg_files : (string, int) Hashtbl.t = Hashtbl.create 16
let dbg_nodes = Buffer.create 4096
let dbg_subprograms : int list ref = ref []       (* DISubprogram ids, reversed *)
let dbg_prov_nodes : int list ref = ref []        (* !march.provenance entries *)

let dbg_reset () =
  dbg_next_id := 6;
  Hashtbl.reset dbg_files;
  Buffer.clear dbg_nodes;
  dbg_subprograms := [];
  dbg_prov_nodes := []

let dbg_fresh () = let n = !dbg_next_id in incr dbg_next_id; n

(* LLVM metadata-string escaping: double quote, backslash and
   non-printables become two-hex-digit escapes. *)
let md_escape s =
  let b = Buffer.create (String.length s) in
  String.iter (fun c ->
      let code = Char.code c in
      if c = '"' || c = '\\' || code < 0x20 || code > 0x7e
      then Buffer.add_string b (Printf.sprintf "\\%02X" code)
      else Buffer.add_char b c) s;
  Buffer.contents b

let dbg_module_file () =
  match !Provenance.module_file with Some f -> f | None -> "<unknown>.march"

let dbg_file_node (path : string) : int =
  match Hashtbl.find_opt dbg_files path with
  | Some id -> id
  | None ->
    let id = if path = dbg_module_file () then 3 else dbg_fresh () in
    Hashtbl.replace dbg_files path id;
    let dir = Filename.dirname path in
    let dir = if Filename.is_relative dir then Filename.concat (Sys.getcwd ()) dir else dir in
    Printf.bprintf dbg_nodes "!%d = !DIFile(filename: \"%s\", directory: \"%s\")\n"
      id (md_escape (Filename.basename path)) (md_escape dir);
    id

(** The ` !dbg !N` suffix for [fn]'s define line (and the matching
    DISubprogram/DILocation pair, plus its !march.provenance entry). *)
let dbg_define_suffix (fn : Tir.fn_def) (fn_llvm_name : string) : string =
  let name = fn.Tir.fn_name in
  let (file, line) = match Provenance.effective_span name with
    | Some sp -> (sp.March_ast.Ast.file, max 1 sp.March_ast.Ast.start_line)
    | None -> (dbg_module_file (), 1) in
  let file_id = dbg_file_node file in
  let sp_id = dbg_fresh () in
  let loc_id = dbg_fresh () in
  assert (loc_id = sp_id + 1);
  Printf.bprintf dbg_nodes
    "!%d = distinct !DISubprogram(name: \"%s\", linkageName: \"%s\", scope: !%d, \
     file: !%d, line: %d, type: !4, scopeLine: %d, spFlags: DISPFlagDefinition, \
     unit: !0)\n"
    sp_id (md_escape name) (md_escape fn_llvm_name) file_id file_id line line;
  Printf.bprintf dbg_nodes "!%d = !DILocation(line: %d, scope: !%d)\n" loc_id line sp_id;
  dbg_subprograms := sp_id :: !dbg_subprograms;
  (match Provenance.find name with
   | Some o ->
     let pid = dbg_fresh () in
     Printf.bprintf dbg_nodes "!%d = !{!\"%s\", !\"%s\"}\n"
       pid (md_escape name) (md_escape (Provenance.render_meta o));
     dbg_prov_nodes := pid :: !dbg_prov_nodes
   | None -> ());
  Printf.sprintf " !dbg !%d" sp_id

(** The module-level block: compile unit, flags, files, and every node
    collected by [dbg_define_suffix]. *)
let dbg_module_block () : string =
  let b = Buffer.create (Buffer.length dbg_nodes + 1024) in
  ignore (dbg_file_node (dbg_module_file ()));   (* ensure !3 exists *)
  Buffer.add_string b "\n!llvm.dbg.cu = !{!0}\n!llvm.module.flags = !{!1, !2}\n";
  (match List.rev !dbg_prov_nodes with
   | [] -> ()
   | ids ->
     Printf.bprintf b "!march.provenance = !{%s}\n"
       (String.concat ", " (List.map (Printf.sprintf "!%d") ids)));
  Buffer.add_string b
    "!0 = distinct !DICompileUnit(language: DW_LANG_C99, file: !3, producer: \"march\", \
     isOptimized: true, runtimeVersion: 0, emissionKind: FullDebug)\n\
     !1 = !{i32 2, !\"Debug Info Version\", i32 3}\n\
     !2 = !{i32 2, !\"Dwarf Version\", i32 4}\n\
     !4 = !DISubroutineType(types: !5)\n\
     !5 = !{}\n";
  Buffer.add_buffer b dbg_nodes;
  Buffer.contents b

(** LLVM's verifier rejects a call without a location inside a function that
    has a DISubprogram when the callee has one too ("inlinable function call
    in a function with debug info must have a !dbg location"), and then DROPS
    the module's debug info entirely.  So every call in a `define … !dbg !N`
    body gets the function's own location, `!dbg !N+1` — still function
    granularity, just stated on each call.  Text pass over the finished
    module, like [Llvm_rc_inline]: calls are printed by a dozen emitter files
    and the attachment must be total. *)
let attach_call_dbg (ir : string) : string =
  let starts_with pre s =
    String.length s >= String.length pre && String.sub s 0 (String.length pre) = pre in
  let contains_dbg s =
    let n = String.length s in
    let rec go i = i + 6 <= n && (String.sub s i 6 = ", !dbg" || go (i + 1)) in
    go 0 in
  let is_call_line t =
    (* `%r = call`, `call`, `tail call`, `musttail call`, `notail call`, `invoke` *)
    let t = match String.index_opt t '=' with
      | Some i when starts_with "%" t -> String.trim (String.sub t (i + 1) (String.length t - i - 1))
      | _ -> t in
    starts_with "call " t || starts_with "tail call " t || starts_with "musttail call " t
    || starts_with "notail call " t || starts_with "invoke " t in
  (* "define … !dbg !N {" -> Some (N+1), the DILocation paired with !N. *)
  let loc_of_define line =
    let marker = " !dbg !" in
    let ml = String.length marker and n = String.length line in
    let rec find i = if i + ml > n then None
      else if String.sub line i ml = marker then Some (i + ml) else find (i + 1) in
    match find 0 with
    | None -> None
    | Some j ->
      let k = ref j in
      while !k < n && line.[!k] >= '0' && line.[!k] <= '9' do incr k done;
      Option.map (fun d -> d + 1) (int_of_string_opt (String.sub line j (!k - j))) in
  let out = Buffer.create (String.length ir + 4096) in
  let cur = ref None in
  List.iter (fun line ->
      if starts_with "define " line then begin
        cur := loc_of_define line;
        Buffer.add_string out line
      end else if line = "}" then begin
        cur := None; Buffer.add_string out line
      end else begin
        (match !cur with
         | Some loc when is_call_line (String.trim line) && not (contains_dbg line) ->
           Buffer.add_string out line;
           Buffer.add_string out (Printf.sprintf ", !dbg !%d" loc)
         | _ -> Buffer.add_string out line)
      end;
      Buffer.add_char out '\n')
    (String.split_on_char '\n' ir);
  (* split_on_char yields a trailing "" for a '\n'-terminated input; drop the
     extra newline we just added for it. *)
  let s = Buffer.contents out in
  if String.length ir > 0 && ir.[String.length ir - 1] = '\n'
  then String.sub s 0 (String.length s - 1) else s

(** See [Llvm_builtins.rc_checks] (the preamble declares the check). *)
let rc_checks = Llvm_builtins.rc_checks

let is_wasm_target = function
  | Native | LinuxGnu _ | Js -> false
  | Wasm64Wasi | Wasm32Wasi | Wasm32Unknown -> true

let is_wasm32 = function
  | Wasm32Wasi | Wasm32Unknown -> true
  | _ -> false

external get_native_triple : unit -> string = "march_tir_native_triple"
let native_triple = lazy (get_native_triple ())

let target_triple = function
  | Native          -> Lazy.force native_triple
  | LinuxGnu { arch = X86_64; _ } -> "x86_64-unknown-linux-gnu"
  | LinuxGnu { arch = Arm64;  _ } -> "aarch64-unknown-linux-gnu"
  | Wasm64Wasi      -> "wasm64-wasi"
  | Wasm32Wasi      -> "wasm32-wasi"
  | Wasm32Unknown   -> "wasm32-unknown-unknown"
  | Js              -> "js"

let target_is_linux = function
  | LinuxGnu _ -> true
  | Native | Wasm64Wasi | Wasm32Wasi | Wasm32Unknown | Js -> false

(** zig cc -target string for a cross target, or None for host/wasm/js. *)
let zig_target = function
  | LinuxGnu { arch = X86_64; glibc_min } -> Some ("x86_64-linux-gnu." ^ glibc_min)
  | LinuxGnu { arch = Arm64;  glibc_min } -> Some ("aarch64-linux-gnu." ^ glibc_min)
  | Native | Wasm64Wasi | Wasm32Wasi | Wasm32Unknown | Js -> None

(** Pointer size in bytes for the target. Dead code, carried verbatim from
    [llvm_emit.ml] (Wave 3 Task 7 move): grepped at move time, no caller
    anywhere in the tree — see specs/todos.md filing. *)
let target_ptr_size = function
  | Native | LinuxGnu _ | Wasm64Wasi | Js -> 8
  | Wasm32Wasi | Wasm32Unknown -> 4

(** LLVM pointer type name for the target. Dead code, same as above. *)
let target_ptr_ty = function
  | Native | LinuxGnu _ | Wasm64Wasi | Js -> "ptr"
  | Wasm32Wasi | Wasm32Unknown -> "ptr"

(** LLVM integer type matching pointer width. Dead code, same as above. *)
let target_int_ty = function
  | Native | LinuxGnu _ | Wasm64Wasi | Js -> "i64"
  | Wasm32Wasi | Wasm32Unknown -> "i32"

(** Emit the LLVM preamble (`declare`d externs for the C runtime / every
    builtin). Wave 3 Task 4 (chunk 2): the ~400-line hand-written declare
    blob moved to [Llvm_builtins.emit_preamble] (generated from the same
    table that drives [is_builtin_fn]/[builtin_ret_ty]/[mangle_extern]).
    This wrapper preserves the public signature (default [~target:Native],
    optional [~repl]) and translates [target_config] to the plain
    [is_wasm]/[triple] values Llvm_builtins needs — Llvm_builtins does not
    depend on [target_config] to avoid a module cycle. *)
let emit_preamble ?(target=Native) ?(repl=false) (buf : Buffer.t) =
  Llvm_builtins.emit_preamble ~is_wasm:(is_wasm_target target) ~triple:(target_triple target) ~repl buf

(* ── Leaf-call detection (emit_fn's reduction-check gate) ────────────────
   [is_leaf_callee] / [expr_has_call] have exactly one consumer each,
   forming a chain whose only use is inside [emit_fn] below (Phase 4
   leaf-function detection) — moved together as a unit. *)

(** True if [name] refers to a provably-terminating call site that does not
    need a reduction check: either a March builtin operator or a C-runtime
    function injected by lower_module (identified by the "march_" prefix, e.g.
    march_compare_int, march_hash_int — see [Tir_names.has_runtime_prefix]). *)
let is_leaf_callee (name : string) : bool =
  Llvm_builtins.is_builtin_fn name || Tir_names.has_runtime_prefix name

(** Returns [true] if [e] contains any non-leaf function call (EApp with a
    non-leaf callee, or any ECallPtr indirect call).  Used to decide whether
    to insert a reduction check: functions whose bodies contain no such calls
    are provably-terminating leaf functions and can skip the check. *)
let rec expr_has_call (e : Tir.expr) : bool =
  match e with
  | Tir.EApp (f, _)      -> not (is_leaf_callee f.Tir.v_name)
  | Tir.ECallPtr _       -> true   (* indirect call — always non-trivial *)
  | Tir.ELet (_, e1, e2) -> expr_has_call e1 || expr_has_call e2
  | Tir.ELetRec (fns, e2) ->
      List.exists (fun fn -> expr_has_call fn.Tir.fn_body) fns
      || expr_has_call e2
  | Tir.ECase (_, arms, def) ->
      List.exists (fun (br : Tir.branch) -> expr_has_call br.Tir.br_body) arms
      || (match def with Some d -> expr_has_call d | None -> false)
  | Tir.ESeq (e1, e2)    -> expr_has_call e1 || expr_has_call e2
  | _                    -> false

(* ── Function emitter ────────────────────────────────────────────────── *)

(** Parameter indices of [fn] that get a NATIVE `<N x T>` SIMD-vector TCO slot
    (register-resident) instead of the default "boxed at rest" `ptr` slot.

    SINGLE SOURCE OF TRUTH for that decision, called from exactly two places
    that MUST agree:
    - [emit_fn]'s per-parameter prologue, which builds the slot; and
    - [emit_module]'s pre-pass, which publishes the answer to call sites via
      [ctx.native_vec_params] so they can release the argument box they created
      (llvm_emit's EApp arm — a native-slot callee provably does one
      getelementptr + load and never retains the pointer).

    They were two copies of the predicate until 2026-08-12. Drift between them
    is a use-after-free in one direction (call site releases a box the callee
    kept) and a leak in the other, and the RSS guard could not see the UAF
    direction — hence the extraction. Note this is deliberately NOT "emit_fn
    reads the table": [Llvm_repl]'s five emit_fn call sites run with an
    unpopulated table, which would silently disable native vector slots in the
    REPL/JIT and reintroduce per-iteration back-edge boxing.

    Mutual-TCO group members are NOT excluded here — [emit_fn] is never called
    for them ([Llvm_tco.emit_mutual_tco_group] emits those, with no native-slot
    arm), so the exclusion belongs at the pre-pass call site, which has the
    group membership in hand. *)
let native_vec_param_idxs (fn : Tir.fn_def) : int list =
  let is_tco =
    Llvm_tco.has_self_tail_call fn.Tir.fn_name fn.Tir.fn_body
    && not (Llvm_builtins.is_builtin_fn fn.Tir.fn_name)
  in
  if not is_tco then []
  else
    List.filter_map (fun x -> x)
      (List.mapi (fun i (v : Tir.var) ->
           if Llvm_ctx.vec_ty_of_tir v.Tir.v_ty <> None then Some i else None)
          fn.Tir.fn_params)

let emit_fn_body ~emit_expr ctx (fn : Tir.fn_def) =
  Hashtbl.clear ctx.Llvm_ctx.local_names;
  Hashtbl.clear ctx.Llvm_ctx.var_slot;
  Hashtbl.clear ctx.Llvm_ctx.var_llvm_ty;
  Hashtbl.clear ctx.Llvm_ctx.let_alias;
  ctx.Llvm_ctx.ret_ty <- fn.Tir.fn_ret_ty;
  ctx.Llvm_ctx.cur_emit_fn <- fn.Tir.fn_name;
  ctx.Llvm_ctx.owned_closure <- None;
  ctx.Llvm_ctx.hr_cur_module <- Llvm_ctx.module_of_name fn.Tir.fn_name;
  let fn_llvm_name = Llvm_builtins.mangle_extern fn.Tir.fn_name in
  (* Closure apply wrappers use the generic ptr ABI (see [is_apply_fn]) so a
     single calling convention works regardless of whether the lambda's return
     type was inferred concretely or left polymorphic.  The body result is
     coerced to ptr below (tagging scalars), matching what every call site
     reads.  void wrappers keep void — there is no value to carry. *)
  let ret_ty =
    let base = Llvm_ctx.llvm_ret_ty ctx fn.Tir.fn_ret_ty in
    if Tir_names.is_apply_fn fn.Tir.fn_name && base <> "void" then "ptr" else base
  in

  (* Detect self-tail-recursion: only do TCO when the function calls itself
     in tail position and is not a closure apply fn (those have a clo arg).
     TCO is enabled whenever ANY self-call is in tail position; the back-edge
     transform in emit_expr is gated on [ctx.tco_in_tail] so that NON-tail
     self-calls (which also occur in mixed functions, e.g. the recursive call
     inside `Cons(x, f(t))`) emit an ordinary call instead of a loop back-edge.
     Without that gate the non-tail call would be turned into a back-edge and
     the surrounding construction silently dropped — a miscompile. *)
  let is_tco =
    Llvm_tco.has_self_tail_call fn.Tir.fn_name fn.Tir.fn_body
    && not (Llvm_builtins.is_builtin_fn fn.Tir.fn_name)
  in

  (* Apply wrappers use the uniform ptr ABI for params too (not just the return
     above): a Float param crosses BOXED as a ptr (float-boxing, Stage 2), so an
     apply fn that mono specialized to a concrete Float param must still DECLARE
     it as ptr — otherwise the ECallPtr call site (which passes a boxed ptr) and
     this definition disagree on register class (FP vs GP) for the float.  The
     entry prologue below unboxes such params back to double for the body. *)
  let is_apply_wrapper = Tir_names.is_apply_fn fn.Tir.fn_name in
  let params_str = String.concat ", " (List.map (fun (v : Tir.var) ->
      let vn = Llvm_ctx.llvm_name v.Tir.v_name in
      let base = Llvm_ctx.llvm_param_ty ~k_table:ctx.Llvm_ctx.k_table v.Tir.v_ty in
      let pty = if is_apply_wrapper && (base = "double" || base = "i64") then "ptr" else base in
      pty ^ " %" ^ vn ^ ".arg"
    ) fn.Tir.fn_params) in

  (* In --compile-so mode, give every non-exported function hidden ELF
     visibility so intra-.so PLT calls resolve to the .so's own definitions
     without going through the process global symbol table (where v1 symbols
     from the server binary would otherwise win).
     Exported symbols that must stay default-visible:
       *_dispatch      — the reload server finds these with dlsym(ACTIVATE)
                         (an app actor's only: a stdlib actor has no slot,
                         see [Hot_reload.is_slot_actor_dispatch])
       *_migrate_state — the __migrate_* alias points to this function; a
                         hidden aliasee with a default-visibility alias is not
                         valid LLVM IR, so keep the migrate_state fn visible
       hr_names members — reloadable boundary functions (e.g. `Server.handle`)
                         must be dlsym-able themselves: any one of them can be
                         the function that changed in a given deploy, and
                         [do_activate] resolves the patch by name. Leaving them
                         default-visible does NOT reopen the "v1 wins" hazard
                         above: every boundary→boundary call in the emitted IR
                         (see [needs_dispatch] in llvm_emit_call.ml: every
                         call whose CALLEE is a boundary fn) is rewritten to
                         an indirect call through march_dispatch_enter/_gen,
                         which looks the callee up in the versioned dispatch
                         table by NAME_ID rather than emitting a direct
                         `call @Server.handle` — so there is no direct
                         intra-.so PLT relocation for these names that process
                         symbol resolution order could hijack. hr_names is the
                         app's own boundary set (module_of_name under the
                         --hot-reload prefix), not the whole linked stdlib, so
                         the exemption's blast radius stays small. *)
  let vis_prefix =
    let fname = fn.Tir.fn_name in
    if ctx.Llvm_ctx.compile_so
       && not (Hot_reload.is_slot_actor_dispatch fname)
       && not (Tir_names.is_migrate_fn_name fname)
       && not (String.ends_with ~suffix:Tir_names.actor_on_stop_suffix fname)
       && Hot_reload.Name_table.id_of ctx.Llvm_ctx.hr_names fname = None
    then "hidden "
    else ""
  in
  let dbg_suffix =
    if !debug_info && not ctx.Llvm_ctx.repl then dbg_define_suffix fn fn_llvm_name else "" in
  Buffer.add_string ctx.Llvm_ctx.buf
    (Printf.sprintf "\ndefine %s%s @%s(%s)%s {\nentry:\n" vis_prefix ret_ty fn_llvm_name params_str dbg_suffix);

  (* A closure may escape into work at a newer epoch, including a C callback.
     Capture routing before the body can release its environment. *)
  let closure_frame = is_apply_wrapper && ctx.Llvm_ctx.hr_config <> None in
  if closure_frame then begin
    match fn.Tir.fn_params with
    | clo :: _ ->
      Llvm_ctx.emit ctx (Printf.sprintf "call void @march_clo_frame_enter(ptr %%%s.arg)"
        (Llvm_ctx.llvm_name clo.Tir.v_name));
      ctx.Llvm_ctx.owned_closure <- Some clo.Tir.v_name;
      Llvm_ctx.emit ctx (Printf.sprintf "call void @march_frame_own_closure(ptr %%%s.arg)"
        (Llvm_ctx.llvm_name clo.Tir.v_name))
    | [] -> failwith "closure apply function has no environment"
  end;
  let leave_closure_frame () =
    if closure_frame then Llvm_ctx.emit ctx "call void @march_frame_leave()"
  in

  (* Alloca + store for each parameter; collect slot info for TCO. *)
  let native_vec_idxs = native_vec_param_idxs fn in
  let param_slots = List.mapi (fun param_idx (v : Tir.var) ->
    let ty = Llvm_ctx.llvm_ty ctx v.Tir.v_ty in
    let slot = Llvm_ctx.alloca_name ctx (Llvm_ctx.llvm_name v.Tir.v_name) in
    let vn = Llvm_ctx.llvm_name v.Tir.v_name in
    (* Task 4b: a SIMD-vector parameter of a SELF-TAIL-RECURSIVE function gets
       a NATIVE (register-resident) `<N x T>` slot instead of the default
       "boxed at rest" `ptr` slot.

       Why only here, and why this is not a general native-vector call ABI:
       [is_tco] means every self-call in tail position was already rewritten
       into a back-edge (a `store` into these very slots + `br`), so for those
       iterations the value never crosses a real LLVM call boundary and needs
       no erased representation at all.  With a `ptr` slot the back-edge's
       [coerce]-to-param-type boxes the accumulator through march_simd_alloc on
       EVERY iteration and the loop immediately unboxes it again — a heap
       allocation plus a round-trip through memory per step, which is what made
       a Simd dot product LOSE to the scalar composition it was meant to beat
       (and leaked one 32-byte cell per iteration, since nothing dec_rc's the
       slot's previous box).  Making the SLOT native leaves the back-edge's
       coerce an identity and keeps the accumulator in a vector register.

       The function's SIGNATURE is deliberately untouched (still `ptr`, via
       llvm_param_ty above): callers keep boxing, so every non-back-edge entry
       — the initial call, an indirect/closure call, a cross-module call — is
       unaffected.  That is the whole point of the targeted shape: accumulator
       loops go fast, everything else stays correct-but-boxed under the one
       uniform ABI.  The entry prologue below therefore UNBOXES the incoming
       boxed argument once per call, exactly as the apply-wrapper Float/Int
       prologues do for their own uniform-ABI params.

       RC: [Rc_types.needs_rc] says true for these TCon types, so Perceus may
       emit EIncRC/EDecRC on the parameter — but llvm_emit's RC arms are all
       guarded by `if ty = "ptr"`, and this slot's [var_llvm_ty] is now the
       vector type, so those ops go inert rather than dec'ing a register
       vector.  Same guard the existing native-vector ELet slots rely on. *)
    let native_vec_slot =
      if List.mem param_idx native_vec_idxs then Llvm_ctx.vec_ty_of_tir v.Tir.v_ty
      else None
    in
    match native_vec_slot with
    | Some vty ->
      Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca %s, align 16" slot vty);
      (* The incoming argument is BOXED (the signature says ptr and every call
         site coerces to it); unbox once, here, into the native slot.

         The box is released by the CALL SITE, not here (fixed 2026-08-12;
         this used to leak 32 bytes per invocation, unbounded — measured 64 MB
         over 2M calls, now 2.7 MB). This function's presence in
         [ctx.native_vec_params] — filled by the pre-pass in [emit_module],
         which recomputes exactly the `native_vec_slot` decision below — tells
         llvm_emit's EApp arm that a vector argument box it created for a call
         to us is safe to `march_decrc` afterwards, BECAUSE the prologue here
         uses the incoming pointer for exactly one getelementptr + load and
         never stores it anywhere. Keep that property: if this arm ever
         retains `%<param>.arg` (stashes it in a slot, a field, a closure),
         the call-site release becomes a use-after-free.

         A `march_decrc_local` HERE would still be wrong, for the reason it
         always was: the emitter cannot tell an owned temporary from a
         borrowed reference to a box someone else owns (a vector living in an
         ADT field, passed straight in). The call site can — it knows whether
         it created the box.

         Complementary invariant on the other side: a vector parameter that
         does NOT get a native slot may escape into a heap aggregate, so its
         box must NOT be released by the caller — pinned by
         test/native/simd_vector_escape_arg.march. Those shapes still leak;
         see specs/todos/2026-08-12-simd-nontco-vector-param-leak.md.

         Full measurement and the ownership map:
         specs/progress/2026-08-11-simd-tco-entry-box-leak.md. *)
      let nv = Llvm_ctx.coerce ctx "ptr" (Printf.sprintf "%%%s.arg" vn) vty in
      Llvm_ctx.emit ctx
        (Printf.sprintf "store %s %s, ptr %%%s.addr, align 16" vty nv slot);
      Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot vty;
      (v.Tir.v_name, slot, vty)
    | None ->
    Llvm_ctx.emit ctx (Printf.sprintf "%%%s.addr = alloca %s" slot ty);
    if is_apply_wrapper && ty = "double" then begin
      (* Float apply-fn param arrives BOXED (uniform ptr ABI, matching the
         ptr-typed signature above); unbox to double for the body's slot. *)
      let d = Llvm_ctx.fresh ctx "cv" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = call double @march_unbox_float(ptr %%%s.arg)" d vn);
      Llvm_ctx.emit ctx (Printf.sprintf "store double %s, ptr %%%s.addr" d slot)
    end else if is_apply_wrapper && ty = "i64" then begin
      (* Int/Bool apply-fn param arrives TAGGED as a ptr (uniform ptr ABI —
         every call path tags scalars, boundaries A+B); conditionally untag
         (ashr iff odd) back to the raw i64 the body reads. *)
      let u = Llvm_ctx.coerce ctx "ptr" (Printf.sprintf "%%%s.arg" vn) "i64" in
      Llvm_ctx.emit ctx (Printf.sprintf "store i64 %s, ptr %%%s.addr" u slot)
    end else begin
      (* An ERASED apply-fn param (still [TVar] after mono, e.g. a
         let-generalized `fn (acc, x) -> acc`) may be handed a boxed Float,
         which every closure caller keeps ([Clo_flags]: a closure call
         consumes every heap argument EXCEPT a boxed Float). The body cannot
         tell: [Borrow.infer_module] pins the param owned, so RC insertion
         releases it at its last use, or at entry when unused. Take the
         callee's own reference to a Float box here, so that release (or a
         store, or handing it back as the result) spends a reference this
         call owns. Any other value passes through untouched. Without it,
         the callee's release freed a box its caller then released again
         (specs/progress/2026-09-30-native-float-arr-fold-unused-elem-double-free.md). *)
      if is_apply_wrapper && param_idx > 0 && ty = "ptr"
         && (match v.Tir.v_ty with Tir.TVar _ -> true | _ -> false) then
        Llvm_ctx.emit ctx
          (Printf.sprintf "call void @march_clo_param_own(ptr %%%s.arg)" vn);
      Llvm_ctx.emit ctx (Printf.sprintf "store %s %%%s.arg, ptr %%%s.addr" ty vn slot)
    end;
    Hashtbl.replace ctx.Llvm_ctx.var_llvm_ty slot ty;
    (v.Tir.v_name, slot, ty)
  ) fn.Tir.fn_params in

  (* Phase 4: leaf-function detection.  A function is a leaf if its body
     contains no non-builtin calls and no indirect calls (ECallPtr).  Leaf
     functions are provably-terminating (they finish in O(1) time per call)
     and therefore do not need a reduction check. *)
  let is_leaf = not (expr_has_call fn.Tir.fn_body) in

  if is_tco then begin
    (* The pending-drop list, if a back edge defers the release of a forwarded
       argument ([Llvm_tco.needs_defer_list]); must live in the entry block. *)
    if Llvm_tco.needs_defer_list [fn.Tir.fn_name] [fn] then
      Llvm_tco.emit_defer_slot_init ctx;
    (* Emit: entry → loop.  The loop block header is the back-edge target. *)
    let loop_lbl = Llvm_ctx.fresh_block ctx "tco_loop" in
    Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" loop_lbl);
    Llvm_ctx.emit_label ctx loop_lbl;
    (* Phase 4: decrement the reduction budget at every loop iteration.
       TCO functions are never leaf (they call themselves), so the check is
       always needed here. *)
    Llvm_ctx.emit_reduction_check ctx;
    (* Snapshot the stack pointer at the top of each iteration so that any
       `alloca` textually inside the loop body (case-branch bindings, struct
       construction, etc.) — which LLVM must treat as a fresh dynamic
       allocation on every dynamic execution of the alloca instruction, since
       it cannot prove the loop runs once — gets freed before the next
       iteration via llvm.stackrestore at each back-edge. Without this, stack
       space accumulates unboundedly across iterations and large loops
       (e.g. folding a 10k-element list) crash with a stack overflow despite
       the loop itself being O(1) stack via the back-edge. *)
    let stack_save = Llvm_ctx.fresh ctx "sp.save" in
    Llvm_ctx.emit ctx (Printf.sprintf "%s = call ptr @llvm.stacksave()" stack_save);
    (* Install TCO context so EApp to self emits a back-edge instead of a call. *)
    ctx.Llvm_ctx.tco_fn_name    <- Some fn.Tir.fn_name;
    ctx.Llvm_ctx.tco_loop_label <- loop_lbl;
    ctx.Llvm_ctx.tco_param_info <- param_slots;
    ctx.Llvm_ctx.tco_in_tail    <- true;
    ctx.Llvm_ctx.tco_stack_save <- stack_save;
    ctx.Llvm_ctx.tco_dup_bound  <- Llvm_tco.dup_bound_vars fn.Tir.fn_body;
    ctx.Llvm_ctx.norm_ret_pos   <- true;
    let (body_ty, body_val) = emit_expr ctx fn.Tir.fn_body in
    ctx.Llvm_ctx.norm_ret_pos   <- false;
    (* Clear TCO state before emitting any other function. *)
    ctx.Llvm_ctx.tco_fn_name <- None;
    ctx.Llvm_ctx.tco_stack_save <- "";
    ctx.Llvm_ctx.tco_dup_bound <- [];
    if ret_ty = "void" then begin
      Llvm_tco.emit_defer_drain ctx;
      leave_closure_frame ();
      Llvm_ctx.emit_term ctx "ret void"
    end else begin
      let final_val = Llvm_ctx.coerce ctx body_ty body_val ret_ty in
      Llvm_tco.emit_defer_drain ctx;
      if ret_ty = "ptr" then Llvm_ctx.disown_closure_value ctx final_val;
      leave_closure_frame ();
      Llvm_ctx.emit_term ctx (Printf.sprintf "ret %s %s" ret_ty final_val)
    end;
    ctx.Llvm_ctx.tco_defer_slot <- ""
  end else begin
    (* Phase 4: insert the reduction check at function entry for non-leaf
       non-TCO functions.  This fires once per call, counting every function
       invocation against the budget. *)
    if not is_leaf then Llvm_ctx.emit_reduction_check ctx;
    (* The body's tail value goes straight to `ret`, which returns an Int
       BARE under lazy normalisation ([Llvm_ctx.emit_wrap_int63]). *)
    ctx.Llvm_ctx.norm_ret_pos <- true;
    let (body_ty, body_val) = emit_expr ctx fn.Tir.fn_body in
    ctx.Llvm_ctx.norm_ret_pos <- false;
    if ret_ty = "void" then begin
      leave_closure_frame ();
      Llvm_ctx.emit_term ctx "ret void"
    end else begin
      let final_val = Llvm_ctx.coerce ctx body_ty body_val ret_ty in
      if ret_ty = "ptr" then Llvm_ctx.disown_closure_value ctx final_val;
      leave_closure_frame ();
      Llvm_ctx.emit_term ctx (Printf.sprintf "ret %s %s" ret_ty final_val)
    end
  end;

  ctx.Llvm_ctx.owned_closure <- None;
  Buffer.add_string ctx.Llvm_ctx.buf "}\n"

(** Return the LLVM `declare` string for a function, for use as a forward
    declaration in subsequent JIT fragments that reference it without redefining it. *)

(** Emit [fn]'s definition.  [hr_cur_fn] names it only while its own body is
    emitted, for the hot-reload self-call rule in [Llvm_emit_call]. *)
let emit_fn_plain ~emit_expr ctx (fn : Tir.fn_def) =
  ctx.Llvm_ctx.hr_cur_fn <- fn.Tir.fn_name;
  Fun.protect ~finally:(fun () -> ctx.Llvm_ctx.hr_cur_fn <- "")
    (fun () -> emit_fn_body ~emit_expr ctx fn)

(** A String-typed module-level `let` (lowered to a zero-arg fn, see
    [Lower_state.note_module_let]) whose value is computed once.

    A reference to a module `let` is a global ADefRef, which Perceus gives no
    RC obligation (the same as a string literal, see
    [Llvm_ctx.intern_string_site]): the caller never drops the value.  Each
    reference used to call the zero-arg fn, so a `let` whose value is built at
    run time (`let t = "a" ++ "b" ++ "c"`, a 3+-way concat that is not folded
    to one literal) allocated a fresh string per reference and leaked it.
    Depot's `Encode.byte_table` leaked 1 KB per encoded integer this way,
    ~2.6 KB per query.

    Instead the body is emitted as [<name>$init] and [<name>] returns the
    string [march_module_let_string] caches, once, as an immortal cell.  That
    is also the interpreter's semantics (a module `let` is evaluated once).
    Only Strings: a String has no fields, so its one cell being immortal makes
    the whole value immortal.  A compound value (a List, a record) would need
    every cell made immortal before it could be shared between threads with
    non-atomic RC on its fields, which needs its type's layout; those still
    re-evaluate per reference.  Not in the REPL, whose fragments re-define
    lets. *)
let memoized_module_let ctx (fn : Tir.fn_def) : bool =
  fn.Tir.fn_params = []
  && fn.Tir.fn_ret_ty = Tir.TString
  && not ctx.Llvm_ctx.repl
  && Lower_state.is_module_init_fn fn.Tir.fn_name

let emit_fn ~emit_expr ctx (fn : Tir.fn_def) =
  if memoized_module_let ctx fn then begin
    let init = { fn with Tir.fn_name = fn.Tir.fn_name ^ "$init" } in
    emit_fn_plain ~emit_expr ctx init;
    let name = Llvm_builtins.mangle_extern fn.Tir.fn_name in
    let init_name = Llvm_builtins.mangle_extern init.Tir.fn_name in
    let cell = Printf.sprintf "@%s$cell" name in
    Buffer.add_string ctx.Llvm_ctx.preamble
      (Printf.sprintf "%s = internal global ptr null\n" cell);
    Buffer.add_string ctx.Llvm_ctx.buf
      (Printf.sprintf
         "\ndefine ptr @%s() {\nentry:\n  %%v = call ptr @march_module_let_string(ptr %s, ptr @%s)\n  ret ptr %%v\n}\n"
         name cell init_name)
  end else
    emit_fn_plain ~emit_expr ctx fn

let fn_declare_str (fn : Tir.fn_def) : string =
  let fn_llvm_name = Llvm_builtins.mangle_extern fn.Tir.fn_name in
  (* No ctx here (JIT forward-declare helper); the REPL never unboxes, so the
     empty table's spelling is exactly the REPL ctx's. *)
  let ret_ty = match fn.Tir.fn_ret_ty with
    | Tir.TUnit -> "void" | t -> Kind.llvm_ty_of Kind.empty t in
  let param_tys = String.concat ", " (List.map (fun (v : Tir.var) ->
      (* Called without ~collision_set (this JIT-fragment forward-`declare`
         helper has no ctx in scope).  Known, low-risk omission: the only thing
         collision_set changes here is whether a forced-Boxed colliding type
         gets `ptr nonnull dereferenceable(16)` vs a niche type's bare `ptr` —
         an LLVM PARAMETER-ATTRIBUTE difference, not an ABI/type difference, and
         in the SAFE direction (a `declare` carrying fewer attributes than its
         `define` stays link-compatible; the attributes are optimizer hints).
         See specs Task 2 note; same class as the wider collision-set threading. *)
      Llvm_ctx.llvm_param_ty v.Tir.v_ty) fn.Tir.fn_params) in
  Printf.sprintf "declare %s @%s(%s)" ret_ty fn_llvm_name param_tys

(* Does [b]'s current contents contain [needle]?  Allocation-free inner
   comparison so a scan over a whole module's IR text stays cheap.  Used only
   by [emit_atom_show_table] to detect a @march_atom_to_string call site. *)
let buffer_contains (b : Buffer.t) (needle : string) : bool =
  let hay = Buffer.contents b in
  let hlen = String.length hay and nlen = String.length needle in
  if nlen = 0 || nlen > hlen then false
  else begin
    let found = ref false and i = ref 0 and last = hlen - nlen in
    while (not !found) && !i <= last do
      let j = ref 0 in
      while !j < nlen && hay.[!i + !j] = needle.[!j] do incr j done;
      if !j = nlen then found := true else incr i
    done;
    !found
  end

(** Show$Atom.show backing: generated hash→name reverse table.

    Atoms compile to nameless FNV-1a i64 hashes (Llvm_ctx.atom_hash), so
    `Show$Atom.show` (registered in lower.ml, body = atom_to_string(x)) can't
    reconstruct `:name` from the runtime value alone.  We emit the whole
    mapping as one generated INTERNAL function per module (the C runtime only
    learns of it through march_set_atom_namer, for Logger's LAtom rendering;
    it defines no symbol of this name that could interpose the module's own
    copy) — a switch over every atom (hash, name) collected during body
    emission (ctx.atom_names, filled by emit_atom + emit_case).  Returning
    `march_string_lit(":name")` mirrors `march_int_to_string` exactly, so RC
    bookkeeping in the caller is identical to the Int/Float/Bool Show impls.

    Emitted into ctx.extra_fns — which BOTH the AOT finalizer (emit_module) and
    every JIT/REPL emitter flush — so the definition is always co-located with
    the call in the SAME LLVM module (JIT fragments are compiled standalone; a
    call with no in-module definition is a clang error).

    Gated on the CALL actually appearing in this module's emitted code, not on
    Show$Atom.show being emitted as a function: the tiny `atom_to_string(x)`
    body is routinely inlined into its caller, so the wrapper vanishes while the
    call to @march_atom_to_string remains.  Scanning the emitted IR is the
    ground truth.  The `not already-defined` guard makes a second call on the
    same ctx a no-op (can't double-define the symbol or its globals).

    [~jit] (every JIT/REPL emitter in llvm_repl.ml) changes two things.  A
    JIT program is split across modules: `show(:zz)` in the program fragment
    calls the precompiled stdlib prelude's Show$Atom.show, i.e. the PRELUDE's
    table, which never saw :zz.  So a JIT module (1) emits its table whenever
    it has atoms of its own, even with no call site, so the runtime registry
    learns them, and (2) asks that registry (march_atom_name_registered,
    march_runtime.c) for a hash its own table lacks before answering
    ":<atom>".  The registry calls each module's pure lookup, never this
    function, so the fallback cannot recurse. *)
(* The runtime symbols whose calls need the table, as the text search
   matched them: `call ptr @<sym>`.  Not [march_logger_dispatch]: it returns
   unit and is emitted as `call void @march_logger_dispatch(`, which the
   search's `call ptr @march_logger_dispatch(` needle never matched (a program
   that logs through Logger also calls [march_logger_get_context]); counting it
   would add the table to a program that calls only the dispatcher
   (test/native/same_named_builtin_abi_parity: ir-oracle red). *)
(* [march_hash_atom] hashes a payload atom's rendering (march_extras.c), which
   names the atom through the registry this table feeds: without it `hash(:foo(1))`
   hashed "<atom>(1)" unless the program also showed an atom. *)
let atom_table_callers = [ "march_atom_to_string"; "march_logger_get_context"; "march_hash_atom" ]

(* Whether the table's call sites are found by searching the emitted text
   rather than read from [Llvm_builtins.called_c_symbol].

   A call to a builtin reaches the IR through [Llvm_builtins.mangle_extern],
   which records the C symbol; program emission resets that table before
   emitting, so for the AOT module it says exactly which runtime symbols the
   code calls (each text search copied and scanned the whole module: 0.2 s on
   a 21 MB module).  JIT/REPL emitters never reset it, so they keep the text
   search (their modules are one fragment each), as does a module with a user
   [extern] bound to one of these C symbols (its calls go through
   [extern_map], not [mangle_extern]). *)
let atom_table_scans ~jit (extern_map : (string, string) Hashtbl.t) : bool =
  jit
  || Hashtbl.fold (fun _ c acc ->
      acc || List.mem c ("march_logger_dispatch" :: atom_table_callers))
       extern_map false

(* The text search: [ctx]'s emitted code calls one of the table's callers (or,
   for a JIT module, has atoms of its own), and does not already define the
   table.  The C runtime renders an LAtom log field through this table too
   (logvalue_scalar_str, march_runtime.c, via the registration [atom_table_ir]
   emits), so a program that logs gets it even when it never calls
   atom_to_string. *)
let atom_table_scan_hit ~jit ctx : bool =
  let in_module s =
    buffer_contains ctx.Llvm_ctx.buf s
    || buffer_contains ctx.Llvm_ctx.extra_fns s
  in
  (in_module "call ptr @march_atom_to_string"
   || in_module "call ptr @march_logger_dispatch("
   || in_module "call ptr @march_logger_get_context("
   || in_module "call i64 @march_hash_atom("
   || (jit && ctx.Llvm_ctx.shape_meta
       && Hashtbl.length ctx.Llvm_ctx.atom_names > 0))
  && not (buffer_contains ctx.Llvm_ctx.extra_fns
            "define internal ptr @march_atom_to_string")

(* The table's IR for [atom_names], to which the runtime's own atoms are
   added. *)
let atom_table_ir ~jit ~shape_meta (atom_names : (int64, string) Hashtbl.t) : string =
  (* Pre-seed the atoms the RUNTIME itself produces (the capability plane's
     :ok/:error from march_send_checked/march_revoke_cap) so they render as
     ":ok"/":error" even when the program never writes those literals —
     without this they fall through to the ":<atom>" fallback below. *)
  List.iter (fun name ->
      let h = Llvm_ctx.atom_hash name in
      if not (Hashtbl.mem atom_names h) then
        Hashtbl.replace atom_names h name)
    ["ok"; "error"];
  (* Sort by hash for deterministic IR (Hashtbl.fold order is unspecified),
     keeping the CAS content hash stable across identical inputs. *)
  let atoms =
    Hashtbl.fold (fun h name acc -> (h, name) :: acc) atom_names []
    |> List.sort (fun (a, _) (b, _) -> Int64.compare a b)
  in
  let b = Buffer.create 4096 in
  List.iteri (fun i (_, name) ->
      let s = ":" ^ name in
      Printf.bprintf b
        "@.atomname_%d = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
        i (String.length s + 1) (Llvm_ctx.llvm_escape_string s)
    ) atoms;
  (* Fallback for any hash not statically known (e.g. a runtime-produced atom
     whose name never appears in source, or a cross-fragment REPL atom). *)
  Buffer.add_string b
    "@.atomname_unknown = private unnamed_addr constant [8 x i8] c\":<atom>\\00\"\n";
  (* The lookup proper: ":name" for a hash this module saw, NULL otherwise.
     The runtime's logger calls it through the registration below, trying
     every registered module's table in turn. *)
  Buffer.add_string b "define internal ptr @march_atom_name_or_null(i64 %h) {\nentry:\n";
  Buffer.add_string b "  switch i64 %h, label %atom_unknown [\n";
  List.iteri (fun i (h, _) ->
      Printf.bprintf b "    i64 %Ld, label %%atom_%d\n" h i
    ) atoms;
  Buffer.add_string b "  ]\n";
  List.iteri (fun i (_, name) ->
      let s = ":" ^ name in
      Printf.bprintf b
        "atom_%d:\n\
        \  %%s%d = call ptr @march_string_lit(ptr @.atomname_%d, i64 %d)\n\
        \  ret ptr %%s%d\n"
        i i i (String.length s) i
    ) atoms;
  Buffer.add_string b "atom_unknown:\n  ret ptr null\n}\n";
  (* Show$Atom.show's backing: the lookup, or ":<atom>" for an unknown
     hash.  INTERNAL linkage, so every module (the AOT program, each REPL
     JIT fragment, each hot patch) calls its own copy.  With default
     linkage a fragment dlopen'd RTLD_GLOBAL on Linux bound its call to the
     first @march_atom_to_string the dynamic linker found (an earlier
     fragment's, or the runtime's since-removed weak NULL stub) and showed
     "null" for `show(:ok)`. *)
  if jit && shape_meta then
    Buffer.add_string b
      "declare ptr @march_atom_name_registered(i64)\n\
       declare ptr @march_atom_value_to_string(ptr)\n\
       define internal ptr @march_atom_to_string(ptr %hp) {\n\
       entry:\n\
      \  %h = ptrtoint ptr %hp to i64\n\
      \  %low = and i64 %h, 1\n\
      \  %cell = icmp eq i64 %low, 0\n\
      \  br i1 %cell, label %atom_cell, label %atom_imm\n\
       atom_cell:\n\
      \  %c = call ptr @march_atom_value_to_string(ptr %hp)\n\
      \  ret ptr %c\n\
       atom_imm:\n\
      \  %s = call ptr @march_atom_name_or_null(i64 %h)\n\
      \  %known = icmp ne ptr %s, null\n\
      \  br i1 %known, label %atom_known, label %atom_other\n\
       atom_known:\n\
      \  ret ptr %s\n\
       atom_other:\n\
      \  %r = call ptr @march_atom_name_registered(i64 %h)\n\
      \  %rknown = icmp ne ptr %r, null\n\
      \  br i1 %rknown, label %atom_reg, label %atom_unknown\n\
       atom_reg:\n\
      \  ret ptr %r\n\
       atom_unknown:\n\
      \  %u = call ptr @march_string_lit(ptr @.atomname_unknown, i64 7)\n\
      \  ret ptr %u\n\
       }\n"
  else if shape_meta then
    (* Native: an even value is a payload-atom cell
       (Tir_names.atom_cell_ctor), rendered by the runtime through the
       registered name tables, this module's included (registered below). *)
    Buffer.add_string b
      "declare ptr @march_atom_value_to_string(ptr)\n\
       define internal ptr @march_atom_to_string(ptr %hp) {\n\
       entry:\n\
      \  %h = ptrtoint ptr %hp to i64\n\
      \  %low = and i64 %h, 1\n\
      \  %cell = icmp eq i64 %low, 0\n\
      \  br i1 %cell, label %atom_cell, label %atom_imm\n\
       atom_cell:\n\
      \  %c = call ptr @march_atom_value_to_string(ptr %hp)\n\
      \  ret ptr %c\n\
       atom_imm:\n\
      \  %s = call ptr @march_atom_name_or_null(i64 %h)\n\
      \  %known = icmp ne ptr %s, null\n\
      \  br i1 %known, label %atom_known, label %atom_unknown\n\
       atom_known:\n\
      \  ret ptr %s\n\
       atom_unknown:\n\
      \  %u = call ptr @march_string_lit(ptr @.atomname_unknown, i64 7)\n\
      \  ret ptr %u\n\
       }\n"
  else
  Buffer.add_string b
    "define internal ptr @march_atom_to_string(ptr %hp) {\n\
     entry:\n\
    \  %h = ptrtoint ptr %hp to i64\n\
    \  %s = call ptr @march_atom_name_or_null(i64 %h)\n\
    \  %known = icmp ne ptr %s, null\n\
    \  br i1 %known, label %atom_known, label %atom_unknown\n\
     atom_known:\n\
    \  ret ptr %s\n\
     atom_unknown:\n\
    \  %u = call ptr @march_string_lit(ptr @.atomname_unknown, i64 7)\n\
    \  ret ptr %u\n\
     }\n";
  (* Register the lookup with the native runtime so Logger can name LAtom
     fields (march_set_atom_namer, march_runtime.c), and unregister it when
     the module is unloaded (a REPL fragment or hot patch being
     dlclose'd), so the runtime never keeps a pointer into unmapped code.
     The WASM runtime has no logger and no such entry points; [shape_meta]
     is the "native runtime present" switch. *)
  if shape_meta then
    Buffer.add_string b
      "declare void @march_set_atom_namer(ptr)\n\
       declare void @march_unset_atom_namer(ptr)\n\
       define internal void @march_atom_namer_register() {\n\
       entry:\n\
      \  call void @march_set_atom_namer(ptr @march_atom_name_or_null)\n\
      \  ret void\n\
       }\n\
       define internal void @march_atom_namer_unregister() {\n\
       entry:\n\
      \  call void @march_unset_atom_namer(ptr @march_atom_name_or_null)\n\
      \  ret void\n\
       }\n\
       @llvm.global_ctors = appending global [1 x { i32, ptr, ptr }] \
       [{ i32, ptr, ptr } { i32 65535, ptr @march_atom_namer_register, ptr null }]\n\
       @llvm.global_dtors = appending global [1 x { i32, ptr, ptr }] \
       [{ i32, ptr, ptr } { i32 65535, ptr @march_atom_namer_unregister, ptr null }]\n";
  Buffer.contents b

let emit_atom_show_table ?(jit = false) ctx =
  let wanted =
    if atom_table_scans ~jit ctx.Llvm_ctx.extern_map
    then atom_table_scan_hit ~jit ctx
    else List.exists Llvm_builtins.called_c_symbol atom_table_callers
  in
  if wanted && not ctx.Llvm_ctx.atom_table_defined then begin
    ctx.Llvm_ctx.atom_table_defined <- true;
    Buffer.add_string ctx.Llvm_ctx.extra_fns
      (atom_table_ir ~jit ~shape_meta:ctx.Llvm_ctx.shape_meta
         ctx.Llvm_ctx.atom_names)
  end

(** Every (registry key, release function) pair [m]'s closure and actor
    allocations ask for, in walk order: a [$Clo_*] or actor allocation whose
    apply function [m] defines, whether or not [m] defines the release
    function too.  [clo_drop_registration] keeps the pairs whose release is
    defined; a REPL/shell fragment, which prunes unreachable functions after
    [Drop.run], keeps the releases named here alive (lib/jit/repl_jit.ml). *)
let closure_drop_wants (m : Tir.tir_module) : (string * string) list =
  let defined = Hashtbl.create 1024 in
  List.iter (fun (fn : Tir.fn_def) -> Hashtbl.replace defined fn.Tir.fn_name ()) m.Tir.tm_fns;
  let acc = ref [] in
  let note clo atoms =
    match atoms with
    | Tir.AVar f :: _ when Tir_names.is_clo_struct clo
                         || Tir_names.is_actor_struct_name clo ->
      (* A closure's key is its apply function, the code pointer at +16.  An
         actor's field 0 holds its dispatch function as a function VALUE, a
         closure cell whose code pointer is the dispatch's [$clo_wrap]
         trampoline; the runtime looks the actor up by that. *)
      let (key, drop) =
        if Tir_names.is_clo_struct clo then
          (Llvm_builtins.mangle_extern f.Tir.v_name, Tir_names.clo_drop_fn_name clo)
        else
          (Llvm_builtins.mangle_extern f.Tir.v_name ^ "$clo_wrap",
           Tir_names.actor_drop_fn_name clo) in
      if Hashtbl.mem defined f.Tir.v_name then acc := (key, drop) :: !acc
    | _ -> ()
  in
  let rec walk (e : Tir.expr) =
    match e with
    | Tir.EAlloc (Tir.TCon (clo, _), atoms) -> note clo atoms
    | Tir.EReuse (_, Tir.TCon (clo, _), atoms) -> note clo atoms
    | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> walk a; walk b
    | Tir.ELetRec (fns, body) ->
      List.iter (fun (fd : Tir.fn_def) -> walk fd.Tir.fn_body) fns; walk body
    | Tir.ECase (_, branches, default) ->
      List.iter (fun (b : Tir.branch) -> walk b.Tir.br_body) branches;
      Option.iter walk default
    | _ -> ()
  in
  List.iter (fun (fn : Tir.fn_def) -> walk fn.Tir.fn_body) m.Tir.tm_fns;
  List.rev !acc

(** [define internal void @march_clo_drops_register()]: hands the runtime
    every (apply function, capture-release function) pair of this program, so
    a closure released without being called releases its captures
    ([march_clo_release], specs/progress/2026-10-05-dropped-closure-captures.md).
    The pairs come from the FINAL module's closure allocations -- field 0 of a
    [$Clo_*] allocation is the apply function the cell will carry -- so a
    pair exists only for a closure type [Drop.run] gave a release function
    (its environment owns its captures) and that is still allocated.  An
    apply function seen with two closure types (none should be) is left out:
    a wrong layout is worse than a leak.  main's prologue calls it once,
    before the scheduler starts.  An actor allocation registers the same way:
    field 0 is the dispatch function's closure value, whose trampoline is
    paired with the actor's state release ([Drop.run]'s [$actordrop$]), which
    the actor's thread runs as it exits. *)
let clo_drop_registration ?(rec_drops : (string * string * string) list = [])
    (m : Tir.tir_module) : string =
  let defined = Hashtbl.create 1024 in
  List.iter (fun (fn : Tir.fn_def) -> Hashtbl.replace defined fn.Tir.fn_name ()) m.Tir.tm_fns;
  let pairs : (string, string option) Hashtbl.t = Hashtbl.create 64 in
  List.iter (fun (key, drop) ->
      if Hashtbl.mem defined drop then
        (match Hashtbl.find_opt pairs key with
         | None -> Hashtbl.replace pairs key (Some drop)
         | Some (Some d) when d = drop -> ()
         | Some _ -> Hashtbl.replace pairs key None))
    (closure_drop_wants m);
  let entries =
    Hashtbl.fold (fun apply d acc ->
        match d with Some drop -> (apply, drop) :: acc | None -> acc) pairs []
    |> List.sort compare
  in
  let n = List.length entries in
  (* Record deep drops, one per shape tagged with one
     ([Llvm_data.shape_drop_registrations]): (descriptor, id cache, drop), so
     the runtime interns the shape and attaches the drop to it
     (specs/progress/2026-10-12-erased-record-shallow-release.md). *)
  let rec_drops = List.filter (fun (_, _, d) -> Hashtbl.mem defined d) rec_drops in
  let nr = List.length rec_drops in
  let rec_decl, rec_call =
    if nr = 0 then ("", "")
    else
      let elems = String.concat ", " (List.concat_map (fun (dg, cg, drop) ->
          [ "ptr " ^ dg; "ptr " ^ cg;
            "ptr @" ^ Llvm_builtins.mangle_extern drop ]) rec_drops) in
      (Printf.sprintf
         "@march_rec_drop_triples = private constant [%d x ptr] [%s]\n\
          declare void @march_record_register_drops(ptr, i64)\n" (3 * nr) elems,
       Printf.sprintf
         "  call void @march_record_register_drops(ptr @march_rec_drop_triples, i64 %d)\n" nr)
  in
  if n = 0 then
    Printf.sprintf "\n%sdefine internal void @march_clo_drops_register() {\nentry:\n%s  ret void\n}\n"
      rec_decl rec_call
  else
    let elems = String.concat ", " (List.concat_map (fun (apply, drop) ->
        [ "ptr @" ^ apply;
          "ptr @" ^ Llvm_builtins.mangle_extern drop ]) entries) in
    Printf.sprintf
      "\n@march_clo_drop_pairs = private constant [%d x ptr] [%s]\n\
       declare void @march_clo_register_drops(ptr, i64)\n\
       %s\
       define internal void @march_clo_drops_register() {\nentry:\n\
      \  call void @march_clo_register_drops(ptr @march_clo_drop_pairs, i64 %d)\n\
       %s\
      \  ret void\n}\n" (2 * n) elems rec_decl n rec_call

(* emit_mutual_tco_group moved to [Llvm_tco] (Wave 3 Task 6, chunk 2).
   Its single call site (emit_module, below) passes emit_expr as a labeled
   callback and qualifies the reference: see Llvm_tco.emit_mutual_tco_group. *)

(* ── Module emitter ──────────────────────────────────────────────────── *)

(** Stable actor-message constructor tags: ["<Actor>_Msg.<Ctor>" -> tag].

    A message is a heap cell whose tag the SENDER's build chose, and after a
    hot deploy the receiver may run a different build: an old task keeps
    sending the old format to an actor that moved, and the runtime hands such
    a message to `<actor>_migrate_msg`. A counter over the program's actor
    message types in build order gave the same constructor a different tag in
    two builds as soon as any handler was added or removed ahead of it, so
    every later actor's queued messages fell to its dispatch's dropping
    default arm, and an old message could not be matched by the migrate
    function at all. The tag is now a function of the qualified constructor
    name alone: 24 bits of the MD5 of ["<Actor>_Msg.<Ctor>"] above
    [actor_message_tag_base], so the range stays exactly the one
    march_runtime.h reserves.

    Keys are assigned in sorted order and a key whose slot is taken probes
    upward (wrapping inside the range), which keeps every tag in one build
    distinct (Finding 19 needs that: a foreign message must never carry a tag
    the receiving actor handles). Probing depends on which other keys are in
    the build, so two colliding keys are the one case where a tag can move
    between builds; at a few hundred constructors in 2^24 slots that is
    rare, and it is no worse than the counter it replaces, which moved
    every tag after any change.

    [pins] adds the constructors of each `*_migrate_msg`'s old message type
    ([Migrate_msg_pins]) under the ACTOR's name, so a removed handler's key
    ("Tally_Msg.Legacy") is in the universe and probes exactly as it did in
    the build that still had it. *)
let actor_msg_tag_table
    ~(pins : (string * string) list) (types : Tir.type_def list)
  : (string, int) Hashtbl.t =
  let keys = ref [] in
  let seen_ty = Hashtbl.create 32 in
  List.iter (function
      | Tir.TDVariant (name, ctors)
        when Tir_names.is_actor_msg_name name && not (Hashtbl.mem seen_ty name) ->
        Hashtbl.replace seen_ty name ();
        List.iter (fun (c, _) -> keys := (name ^ "." ^ c) :: !keys) ctors
      | Tir.TDVariant (name, ctors) ->
        (match List.assoc_opt name pins with
         | Some actor_msg when not (Hashtbl.mem seen_ty name) ->
           Hashtbl.replace seen_ty name ();
           List.iter (fun (c, _) -> keys := (actor_msg ^ "." ^ c) :: !keys) ctors
         | _ -> ())
      | _ -> ()) types;
  let keys = List.sort_uniq compare !keys in
  let range = Llvm_builtins.actor_message_tag_limit - Llvm_builtins.actor_message_tag_base in
  if List.length keys > range then
    failwith (Printf.sprintf
      "actor-message constructor tag range exhausted (%d constructors, %d tags)"
      (List.length keys) range);
  let used = Hashtbl.create (2 * List.length keys + 1) in
  let out = Hashtbl.create (2 * List.length keys + 1) in
  List.iter (fun key ->
      let d = Digest.string key in
      let h = (Char.code d.[0] lsl 16) lor (Char.code d.[1] lsl 8) lor Char.code d.[2] in
      let rec place slot =
        if Hashtbl.mem used slot then place ((slot + 1) mod range)
        else slot in
      let slot = place (h mod range) in
      Hashtbl.replace used slot ();
      Hashtbl.replace out key (Llvm_builtins.actor_message_tag_base + slot))
    keys;
  out

(** The pins [variant_ctor_tags] uses by default: this compilation's
    [Migrate_msg_pins], as (old type declaration, `<Actor>_Msg`). *)
let current_migrate_pins (types : Tir.type_def list) : (string * string) list =
  List.filter_map (function
      | Tir.TDVariant (n, _) ->
        Option.map (fun a -> (n, a)) (Migrate_msg_pins.actor_of_decl n)
      | _ -> None) types

(** Per-constructor heap tags for [types], in declaration order, exactly as
    {!build_ctor_info} installs them: [type_name -> tag list], one tag per
    constructor of that [TDVariant].

    Extracted so that a SECOND consumer — the REPL's heap pretty-printer,
    which must turn a tag read out of a live value back into a constructor
    name — can ask for the numbering instead of assuming "tag = index in the
    ctor list".  That assumption is false for the global-tag ranges
    below, and the REPL only started tripping over it once stdlib's
    [type_def]s became visible to expression fragments — which is what puts a
    prompt-declared `Color` in a collision set with stdlib's `Color` and
    `Plot.Color` in the first place.

    Actor-message tags are a stable function of the qualified constructor
    name ({!actor_msg_tag_table}); a `*_migrate_msg`'s old message type
    ([pins], default: this compilation's [Migrate_msg_pins]) takes the tags
    its actor's constructors of the same names have. The collision range is
    still handed out by a counter walking [types] front to back, so a caller
    must pass the SAME list, in the SAME order, that the code it is
    interpreting was compiled with. Duplicated type names consume counter
    values here exactly as they do in [build_ctor_info] — the counter
    advances before the first-wins check there, so the two walks stay in
    lockstep.

    Reserved monitor-ABI types are reported with their canonical tags rather
    than a counter's; [build_ctor_info] seeds those separately and only
    validates the declaration it later meets. *)
let variant_ctor_tags
    ?pins
    ~(collision_set : (string, string list) Hashtbl.t)
    (types : Tir.type_def list) : (string, int list) Hashtbl.t =
  let pins = match pins with Some p -> p | None -> current_migrate_pins types in
  let out : (string, int list) Hashtbl.t = Hashtbl.create 64 in
  let actor_tags = actor_msg_tag_table ~pins types in
  let actor_tag key = match Hashtbl.find_opt actor_tags key with
    | Some t -> t
    | None -> failwith ("actor-message tag table has no row for " ^ key) in
  let collision_tag = ref Llvm_builtins.collision_tag_base in
  let reserve ~kind ~limit next =
    let tag = !next in
    if tag >= limit then
      failwith (Printf.sprintf
        "%s constructor tag range exhausted before reserved monitor ABI (next=0x%08x, limit=0x%08x)"
        kind tag limit);
    incr next;
    tag
  in
  List.iter (fun td ->
    match td with
    | Tir.TDVariant (name, ctors) when name = "Down" || name = "DownReason" ->
      let tags =
        List.map (fun (ctor_name, _) ->
          match name, ctor_name with
          | "Down", "Down" -> Llvm_builtins.monitor_down_tag
          | "DownReason", "Normal" -> Llvm_builtins.monitor_reason_normal_tag
          | "DownReason", "Killed" -> Llvm_builtins.monitor_reason_killed_tag
          | "DownReason", "Crash" -> Llvm_builtins.monitor_reason_crash_tag
          (* An incompatible redeclaration: [build_ctor_info] raises on it.
             Report -1 rather than raising, so a display-only caller of this
             function cannot take the REPL down over it. *)
          | _ -> (-1)) ctors in
      if not (Hashtbl.mem out name) then Hashtbl.replace out name tags
    | Tir.TDVariant (name, ctors) when Tir_names.is_actor_msg_name name ->
      let tags = List.map (fun (c, _) -> actor_tag (name ^ "." ^ c)) ctors in
      if not (Hashtbl.mem out name) then Hashtbl.replace out name tags
    | Tir.TDVariant (name, ctors) when List.mem_assoc name pins ->
      let actor_msg = List.assoc name pins in
      let tags = List.map (fun (c, _) -> actor_tag (actor_msg ^ "." ^ c)) ctors in
      if not (Hashtbl.mem out name) then Hashtbl.replace out name tags
    | Tir.TDVariant (name, ctors)
      when Collision_set.is_colliding collision_set name ->
      let tags = List.map (fun _ ->
        reserve ~kind:"colliding-user-type"
          ~limit:Llvm_builtins.collision_tag_limit collision_tag) ctors in
      if not (Hashtbl.mem out name) then Hashtbl.replace out name tags
    | Tir.TDVariant (name, ctors) ->
      let tags = List.mapi (fun i _ ->
        if i >= Llvm_builtins.ordinary_ctor_tag_limit then
          failwith (Printf.sprintf
            "ordinary constructor numbering for %s reached reserved global tag space at index %d"
            name i);
        i) ctors in
      if not (Hashtbl.mem out name) then Hashtbl.replace out name tags
    | Tir.TDRecord _ | Tir.TDClosure _ -> ()
  ) types;
  out

let build_ctor_info ctx (m : Tir.tir_module) =
  (* Runtime-originated monitor values exist even when source never declares
     their nominal types. Seed their canonical lowering metadata before
     walking user TIR, then treat any same-named source TIR as a declaration
     to validate rather than as authority to replace the ABI shape. *)
  let down_reason_ctors =
    [("Normal", []); ("Killed", []); ("Crash", [Tir.TString])]
  in
  let down_ctors =
    [("Down", [Tir.TInt; Tir.TCon ("Pid", [Tir.TVar "a"]);
                Tir.TCon ("DownReason", [])])]
  in
  let seed_reserved_type type_name params ctors =
    Hashtbl.replace ctx.Llvm_ctx.type_params type_name params;
    List.iter (fun (ctor_name, field_tys) ->
      let tag =
        match type_name, ctor_name with
        | "Down", "Down" -> Llvm_builtins.monitor_down_tag
        | "DownReason", "Normal" -> Llvm_builtins.monitor_reason_normal_tag
        | "DownReason", "Killed" -> Llvm_builtins.monitor_reason_killed_tag
        | "DownReason", "Crash" -> Llvm_builtins.monitor_reason_crash_tag
        | _ -> failwith "invalid canonical monitor constructor"
      in
      Hashtbl.replace ctx.Llvm_ctx.ctor_info (type_name ^ "." ^ ctor_name)
        { Llvm_ctx.ce_tag = tag; ce_fields = field_tys;
          ce_type_id = Llvm_ctx.type_id_of_name type_name };
      Hashtbl.replace ctx.Llvm_ctx.poly_ctors (type_name, ctor_name) field_tys
    ) ctors
  in
  seed_reserved_type "DownReason" [] down_reason_ctors;
  seed_reserved_type "Down" ["a"] down_ctors;
  (* Finding-19 memory-safety fix: actor message variant constructors
     (<Actor>_Msg) get GLOBALLY-unique heap tags across all actors, not the
     per-variant 0-based tag ordinary ADTs use.  Rationale: a message meant for
     actor B may be delivered to actor A's mailbox (send does not gate by
     target actor — a separate, deferred type-system gap).  With per-actor
     0-based tags, B's first message ctor and A's first message ctor both carry
     tag 0, so A's dispatch ECase reads tag 0 and MISROUTES B's payload into A's
     first handler at the wrong type (memory-unsafe).  A global tag makes B's
     ctor tag distinct from every one of A's, so it falls to A's dispatch
     default arm and is dropped (parity with the interpreter's silent drop).
     Base is well clear of small-ADT tags and of MARCH_MIGRATE_TAG
     (0x4D494752); i32 header field, so ~0x60000000 headroom remains. *)
  (* Both global tag counters, and ordinary 0-based numbering, now come from
     [variant_ctor_tags] above — the SAME walk in the SAME order, so that the
     REPL's pretty-printer can ask for this numbering rather than reproduce
     it.  [tag_of name i] is total: a name the table has no row for falls back
     to the declaration index, which is what the ordinary arm would have
     assigned anyway. *)
  let tag_table =
    variant_ctor_tags ~collision_set:ctx.Llvm_ctx.collision_set m.Tir.tm_types in
  let tag_of name i =
    match Hashtbl.find_opt tag_table name with
    | Some tags -> (match List.nth_opt tags i with Some t -> t | None -> i)
    | None -> i
  in
  List.iter (fun td ->
    match td with
    | Tir.TDVariant (_name, ctors)
      when _name = "Down" || _name = "DownReason" ->
      let expected = if _name = "Down" then down_ctors else down_reason_ctors in
      if ctors <> expected then
        failwith (Printf.sprintf
          "reserved monitor ABI type %s has an incompatible declaration"
          _name)
    | Tir.TDVariant (_name, ctors) when Tir_names.is_actor_msg_name _name ->
      (* Actor message type: assign global tags, but otherwise identical to the
         generic TDVariant arm (type_params + qualified ctor_info key +
         poly_ctors), so send-site EAlloc and dispatch ECase resolve the same
         ce_tag from the same key. *)
      let seen = Hashtbl.create 4 in
      let params = ref [] in
      let rec collect_tvars = function
        | Tir.TVar n ->
          if not (Hashtbl.mem seen n) then begin
            Hashtbl.add seen n (); params := n :: !params
          end
        | Tir.TCon (_, args) -> List.iter collect_tvars args
        | Tir.TFn (ps, r)   -> List.iter collect_tvars ps; collect_tvars r
        | Tir.TTuple ts     -> List.iter collect_tvars ts
        | Tir.TPtr t        -> collect_tvars t
        | _                 -> ()
      in
      List.iter (fun (_, field_tys) -> List.iter collect_tvars field_tys) ctors;
      Hashtbl.replace ctx.Llvm_ctx.type_params _name (List.rev !params);
      List.iteri (fun i (ctor_name, field_tys) ->
        let g = tag_of _name i in
        let key = _name ^ "." ^ ctor_name in
        if not (Hashtbl.mem ctx.Llvm_ctx.ctor_info key) then
          Hashtbl.replace ctx.Llvm_ctx.ctor_info key
            { Llvm_ctx.ce_tag = g; ce_fields = field_tys;
              ce_type_id = Llvm_ctx.type_id_of_name _name };
        if not (Hashtbl.mem ctx.Llvm_ctx.poly_ctors (_name, ctor_name)) then
          Hashtbl.replace ctx.Llvm_ctx.poly_ctors (_name, ctor_name) field_tys
      ) ctors
    | Tir.TDVariant (_name, ctors) when Collision_set.is_colliding ctx.Llvm_ctx.collision_set _name ->
      (* Same-short-name type declared by >=2 modules: assign globally-unique
         tags from the dedicated [collision_tag] counter, otherwise identical
         to the generic TDVariant arm below (type_params + qualified
         ctor_info key + poly_ctors). A later runtime tag switch (Task 4/5)
         needs every one of this type's constructors to carry a tag no other
         colliding type's constructor can also carry, since the static
         [Tir.ty] stays the bare, unqualified [TCon(short_name, _)] for both
         declaring modules (see [Collision_set]'s module doc — never qualify
         TCon references, only ctor identity/impl module/runtime tags carry
         module identity). *)
      let seen = Hashtbl.create 4 in
      let params = ref [] in
      let rec collect_tvars = function
        | Tir.TVar n ->
          if not (Hashtbl.mem seen n) then begin
            Hashtbl.add seen n (); params := n :: !params
          end
        | Tir.TCon (_, args) -> List.iter collect_tvars args
        | Tir.TFn (ps, r)   -> List.iter collect_tvars ps; collect_tvars r
        | Tir.TTuple ts     -> List.iter collect_tvars ts
        | Tir.TPtr t        -> collect_tvars t
        | _                 -> ()
      in
      List.iter (fun (_, field_tys) -> List.iter collect_tvars field_tys) ctors;
      Hashtbl.replace ctx.Llvm_ctx.type_params _name (List.rev !params);
      List.iteri (fun i (ctor_name, field_tys) ->
        let g = tag_of _name i in
        let key = _name ^ "." ^ ctor_name in
        if not (Hashtbl.mem ctx.Llvm_ctx.ctor_info key) then
          Hashtbl.replace ctx.Llvm_ctx.ctor_info key
            { Llvm_ctx.ce_tag = g; ce_fields = field_tys;
              ce_type_id = Llvm_ctx.type_id_of_name _name };
        if not (Hashtbl.mem ctx.Llvm_ctx.poly_ctors (_name, ctor_name)) then
          Hashtbl.replace ctx.Llvm_ctx.poly_ctors (_name, ctor_name) field_tys
      ) ctors
    | Tir.TDVariant (_name, ctors) ->
      (* Collect free type-variable names in declaration order for poly resolution *)
      let seen = Hashtbl.create 4 in
      let params = ref [] in
      let rec collect_tvars = function
        | Tir.TVar n ->
          if not (Hashtbl.mem seen n) then begin
            Hashtbl.add seen n ();
            params := n :: !params
          end
        | Tir.TCon (_, args) -> List.iter collect_tvars args
        | Tir.TFn (ps, r)   -> List.iter collect_tvars ps; collect_tvars r
        | Tir.TTuple ts     -> List.iter collect_tvars ts
        | Tir.TPtr t        -> collect_tvars t
        | _                 -> ()
      in
      List.iter (fun (_, field_tys) -> List.iter collect_tvars field_tys) ctors;
      let param_names = List.rev !params in
      Hashtbl.replace ctx.Llvm_ctx.type_params _name param_names;
      List.iteri (fun idx (ctor_name, field_tys) ->
        let tag_idx = tag_of _name idx in
        (* Use a type-qualified key "TypeName.CtorName" so that two different
           ADTs with the same constructor name (e.g. List.Cons and Tree.Cons)
           never collide in ctor_info.  lower.ml embeds the same qualified key
           in EAlloc (TCon ("TypeName.CtorName", [])), and emit_case qualifies
           br_tag with scrut_tir_ty before the lookup.
           Use first-wins semantics to avoid collisions when two types from
           different modules share the same short name (e.g. Depot.Query.Query
           and Ast.Query both lower to TDVariant("Query", ...)). *)
        let key = _name ^ "." ^ ctor_name in
        if not (Hashtbl.mem ctx.Llvm_ctx.ctor_info key) then
          Hashtbl.replace ctx.Llvm_ctx.ctor_info key
            { Llvm_ctx.ce_tag = tag_idx; ce_fields = field_tys;
              ce_type_id = Llvm_ctx.type_id_of_name _name };
        if not (Hashtbl.mem ctx.Llvm_ctx.poly_ctors (_name, ctor_name)) then
          Hashtbl.replace ctx.Llvm_ctx.poly_ctors (_name, ctor_name) field_tys
      ) ctors
    | Tir.TDRecord (_name, fields) ->
      Hashtbl.replace ctx.Llvm_ctx.ctor_info _name
        { Llvm_ctx.ce_tag = 0; ce_fields = List.map snd fields; ce_type_id = 0 };
      Hashtbl.replace ctx.Llvm_ctx.field_map _name fields
    | Tir.TDClosure (_name, field_tys) ->
      Hashtbl.replace ctx.Llvm_ctx.ctor_info _name
        { Llvm_ctx.ce_tag = 0; ce_fields = field_tys; ce_type_id = 0 }
  ) m.Tir.tm_types

(** TIR verifier check 4 (representation invariants), at emission: the
    decisions codegen COMMITTED to, read back from the repr audit table and
    [ctx.ctor_info] after the module is emitted (see the {1 Check 4} section
    of {!Tir_verify}).  Returns [(type, message)] findings.

    - A type's recorded encodings do not mix families (Boxed / Niche /
      Newtype / Unboxed) for one payload, or through a site that had no
      payload to go on: the MARCH_REPR_AUDIT conditions, now failures.
    - A type in a collision group (one short name, several declaring
      modules) is Boxed at every site: [Kind.repr_of] forces it, so a niche or
      unboxed encoding means a site decided without the kind table.
    - Its constructors carry tags from the collision range, and no two
      constructors in the group share one: a match on the bare short name
      tells the declaring modules apart only by tag. *)
let repr_finding msg = "[llvm-emit] repr/" ^ msg

(** Check 4a: the repr audit's flagged types ({!Llvm_ctx.repr_audit_flagged}). *)
let repr_mix_findings flagged : (string * string) list =
  List.map (fun (ty, families, kind, es) ->
      (ty, repr_finding (Printf.sprintf "mixed: `%s` is encoded as %s (%s): %s" ty
                           (String.concat " and " families) kind
                           (String.concat "; " (List.map (fun (p, f, s) ->
                                Printf.sprintf "%s payload=%s at %s" f p s) es)))))
    flagged

(** Check 4b: every recorded encoding of a type in a collision group is Boxed.
    [recorded]: [(type, [(payload, family, site)])], the audit table's rows. *)
let collision_repr_findings ~collision_set recorded : (string * string) list =
  List.concat_map (fun (ty, entries) ->
      if not (Collision_set.is_colliding collision_set ty) then []
      else
        List.filter_map (fun (p, f, s) ->
            if f = "Boxed" then None
            else Some (ty, repr_finding (Printf.sprintf
                "collision: `%s` shares its short name with another module's \
                 type, so it must be Boxed, but %s encodes it as %s (payload=%s)"
                ty s f p)))
          (List.sort_uniq compare entries))
    recorded

(** Check 4c: a collision group's constructor tags are in the collision range
    and pairwise distinct.  [ctors name] is a variant's constructors,
    [tag_of "Type.Ctor"] the tag codegen installed. *)
let collision_tag_findings ~collision_set ~(ctors : string -> string list option)
    ~(tag_of : string -> int option) : (string * string) list =
  let findings = ref [] in
  let report ty msg = findings := (ty, repr_finding msg) :: !findings in
  Hashtbl.iter (fun short names ->
      let seen = Hashtbl.create 16 in
      List.iter (fun name ->
          (* The builtin Option/Result/List keep their runtime-fixed tags even
             when a user type shares the short name: they are not colliding
             ([Collision_set.is_colliding]); the user's type is. *)
          if Collision_set.is_colliding collision_set name then
          match ctors name with
          | None -> ()
          | Some cs ->
            List.iter (fun ctor ->
                let key = name ^ "." ^ ctor in
                match tag_of key with
                | None -> ()
                | Some tag ->
                  if tag < Llvm_builtins.collision_tag_base
                  || tag >= Llvm_builtins.collision_tag_limit then
                    report name (Printf.sprintf "collision: `%s` (short name `%s` is \
                                                 declared by %s) has tag 0x%x, outside \
                                                 the collision range" key short
                                   (String.concat ", " (List.sort compare names)) tag);
                  (match Hashtbl.find_opt seen tag with
                   | Some other when other <> key ->
                     report name (Printf.sprintf "collision: `%s` and `%s` share tag \
                                                  0x%x, so a match on `%s` cannot \
                                                  tell them apart" other key tag short)
                   | _ -> Hashtbl.replace seen tag key))
              cs)
        (List.sort compare names))
    collision_set;
  !findings

(** TIR verifier check 4 (representation invariants), at emission: the
    decisions codegen COMMITTED to, read back from the repr audit table and
    [ctx.ctor_info] after the module is emitted (the {1 Check 4} section of
    {!Tir_verify}).  4a: no type mixes encoding families for one payload, or
    through a site with no payload to go on.  4b: a type in a collision group
    (one short name, several declaring modules) is Boxed at every site.  4c:
    the group's constructor tags are in the collision range and distinct, the
    only way a match on the bare short name tells the modules apart. *)
let check4_findings ctx (m : Tir.tir_module) : (string * string) list =
  let collision_set = ctx.Llvm_ctx.collision_set in
  let variants = Hashtbl.create 16 in
  List.iter (function
      | Tir.TDVariant (n, cs) when not (Hashtbl.mem variants n) ->
        Hashtbl.add variants n (List.map fst cs)
      | _ -> ()) m.Tir.tm_types;
  let recorded =
    Hashtbl.fold (fun ty entries acc -> (ty, !entries) :: acc) Llvm_ctx._repr_audit [] in
  List.sort_uniq compare
    (repr_mix_findings (Llvm_ctx.repr_audit_flagged ())
     @ collision_repr_findings ~collision_set recorded
     @ collision_tag_findings ~collision_set ~ctors:(Hashtbl.find_opt variants)
         ~tag_of:(fun key -> Option.map (fun e -> e.Llvm_ctx.ce_tag)
                     (Hashtbl.find_opt ctx.Llvm_ctx.ctor_info key)))

(* ── The function table (Diagnostics crash-report frames) ───────────────
   A compiled program's main registers a table of every function its module
   defines: readable source name, file, definition line and address
   (march_runtime.c's march_fn_table_register).  A crash report maps each
   return address on the failing stack to the entry at or below it, so its
   frames are named from the program itself: on any platform (dladdr sees only
   exported symbols, which a Linux executable does not export), with source
   names rather than mangled ones, and with anything outside the table known
   to be runtime code.  @march_text_end, defined last, bounds the last entry:
   the module's functions are laid out in definition order in one object.
   A function with no source span (drop glue, closure wrappers, actor
   dispatch) is an entry with no name, so its frames are skipped but still
   bounded.  alwaysinline helpers are left out: listing one would keep its
   body alive after it was inlined everywhere. *)

(* The defined function names of [ir], in definition order, with whether the
   definition is alwaysinline. *)
let fn_table_defines (ir : string) : (string * bool) list =
  let acc = ref [] in
  List.iter (fun line ->
      if String.length line > 7 && String.sub line 0 7 = "define " then
        match String.index_opt line '@' with
        | None -> ()
        | Some at ->
          let rest = String.sub line (at + 1) (String.length line - at - 1) in
          let name =
            if rest <> "" && rest.[0] = '"' then
              (match String.index_from_opt rest 1 '"' with
               | Some q -> Some (String.sub rest 1 (q - 1))
               | None -> None)
            else
              (match String.index_opt rest '(' with
               | Some p -> Some (String.sub rest 0 p)
               | None -> None)
          in
          (match name with
           | Some n ->
             let contains sub =
               let ls = String.length line and lsub = String.length sub in
               let rec go i = i + lsub <= ls && (String.sub line i lsub = sub || go (i + 1)) in
               go 0 in
             acc := (n, contains "alwaysinline") :: !acc
           | None -> ()))
    (String.split_on_char '\n' ir);
  List.rev !acc

(* How a crash report names [fn_name]: the source function, without the
   specialisation suffixes passes add ("List.append$dps$...", "f$Int"), and
   a lambda as "<host>.{fn}". *)
let fn_table_display (fn_name : string) : string =
  let base n = match String.index_opt n '$' with
    | None | Some 0 -> n
    | Some i -> String.sub n 0 i in
  if fn_name <> "" && fn_name.[0] = '$' then
    match Provenance.find fn_name with
    | Some { Provenance.host = Some h; _ } -> base h ^ ".{fn}"
    | _ -> "{fn}"
  else base fn_name

(* The table's globals and the end marker, for the functions [ir] defines;
   [tir_name_of] maps an LLVM name back to its TIR function. *)
let fn_table_block (ir : string) (tir_name_of : string -> string option) : string =
  let b = Buffer.create 4096 in
  let strings : (string, string) Hashtbl.t = Hashtbl.create 64 in
  let n_str = ref 0 in
  let str s =
    match Hashtbl.find_opt strings s with
    | Some g -> g
    | None ->
      let g = Printf.sprintf "@.fnt.s%d" !n_str in
      incr n_str;
      Hashtbl.replace strings s g;
      Printf.bprintf b "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
        g (String.length s + 1) (Llvm_ctx.llvm_escape_string s);
      g
  in
  let ref_of n =
    if String.exists (fun c -> not (Char.code c < 128 &&
                                    (c = '_' || c = '.' || c = '$' || c = '-'
                                     || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                                     || (c >= '0' && c <= '9')))) n
    then Printf.sprintf "@\"%s\"" n else "@" ^ n in
  let entries =
    List.filter_map (fun (n, inl) ->
        if inl || n = "main" then None
        else
          let info = match tir_name_of n with
            | None -> None
            | Some t ->
              (match Provenance.effective_span t with
               | Some sp when sp.March_ast.Ast.start_line > 0 ->
                 Some (fn_table_display t, Provenance.display_file sp.March_ast.Ast.file,
                       sp.March_ast.Ast.start_line)
               | _ -> None) in
          let fields = match info with
            | Some (disp, file, line) ->
              Printf.sprintf "ptr %s, ptr %s, i64 %d" (str disp) (str file) line
            | None -> "ptr null, ptr null, i64 0" in
          (* The function pointer last: "ptr @f," is how a hot-reload slot
             publish reads, and IR checks look for exactly that. *)
          Some (Printf.sprintf "{ ptr, ptr, i64, ptr } { %s, ptr %s }" fields (ref_of n)))
      (fn_table_defines ir)
  in
  Printf.bprintf b
    "@march_fn_table = private constant [%d x { ptr, ptr, i64, ptr }] [\n  %s\n]\n\
     @march_fn_table_len = private constant i64 %d\n\
     define void @march_text_end() noinline nounwind {\nentry:\n  ret void\n}\n"
    (List.length entries) (String.concat ",\n  " entries) (List.length entries);
  Buffer.contents b

(** An Int is 63 bits, a C [int64_t] 64: an extern that returns [Int] can
    hand back a value with no March representation, which every later use
    would silently wrap (the lazy int63 normalisation).  Such an extern's
    calls go through a small wrapper, [ffi_int_shim_name], that panics
    "extern `sym` returned v, outside Int's range" instead, as the
    interpreter's [dynamic_ffi_call] does.  Not for [blocking] or [raises]
    externs (their own call wrappers), nor for the runtime's own [march_*]
    symbols, which a fixture may bind and which return in-range values. *)
let ffi_int_shim_wanted (ed : Tir.extern_decl) =
  ed.ed_ret = Tir.TInt && not ed.ed_blocking && not ed.ed_raises
  && not (String.length ed.ed_c_name >= 6 && String.sub ed.ed_c_name 0 6 = "march_")

let ffi_int_shim_name (ed : Tir.extern_decl) = ed.ed_c_name ^ "..march_i63"

(** Map each user `extern` to its C symbol and signature in [ctx], so calls
    to it emit as direct C calls.  Shared by [emit_module] and the REPL's
    fragment emitter ([Llvm_repl.emit_fns_fragment]). *)
let register_externs ctx (externs : Tir.extern_decl list) =
  List.iter (fun (ed : Tir.extern_decl) ->
      Hashtbl.replace ctx.Llvm_ctx.extern_map ed.ed_march_name
        (if ffi_int_shim_wanted ed then ffi_int_shim_name ed else ed.ed_c_name);
      if ed.ed_blocking then Hashtbl.replace ctx.Llvm_ctx.blocking_externs ed.ed_march_name ();
      if ed.ed_raises then Hashtbl.replace ctx.Llvm_ctx.raises_externs ed.ed_march_name ();
      Hashtbl.replace ctx.Llvm_ctx.top_fns ed.ed_march_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty ed.ed_march_name ed.ed_ret;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams ed.ed_march_name (List.length ed.ed_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys ed.ed_march_name ed.ed_params
    ) externs

(** Append a `declare` for each user `extern` to [out], which already holds
    the preamble, plus the helpers `blocking`/`raises` externs call; returns
    the set of C symbols the preamble itself declared.  Shared by
    [emit_module] and [Llvm_repl.emit_fns_fragment]. *)
let emit_extern_declares ?(target=Native) ctx out (externs : Tir.extern_decl list) =
  (* An extern may bind a C symbol the preamble ALREADY declared (e.g.
     `fn live_allocs(): Int = "march_live_allocs"`, which test/native's FFI
     fixtures use as a convenient real runtime symbol). Emitting our own
     `declare` for it too is an "invalid redefinition of function" hard error
     from the LLVM parser, so the whole module fails to compile. Skip those.
     The set is derived from the text the preamble JUST emitted rather than
     from Llvm_builtins' tables, so it is automatically correct for whatever
     this target/repl configuration actually declared — a table-driven guess
     would wrongly skip a native-only symbol when emitting WASM and drop a
     declare that really was needed. Signature-wise the preamble's line wins,
     which is what a C header would do; call sites are typed at the call in
     opaque-pointer LLVM, so the extern's own signature is not load-bearing
     here. *)
  let preamble_declared : (string, unit) Hashtbl.t = Hashtbl.create 512 in
  String.split_on_char '\n' (Buffer.contents out)
  |> List.iter (fun line ->
      let line = String.trim line in
      if String.length line > 8 && String.sub line 0 8 = "declare " then
        match String.index_opt line '@' with
        | None -> ()
        | Some at ->
            let rest = String.sub line (at + 1) (String.length line - at - 1) in
            let stop =
              match String.index_opt rest '(' with
              | Some i -> i
              | None -> String.length rest in
            let sym = String.trim (String.sub rest 0 stop) in
            if sym <> "" then Hashtbl.replace preamble_declared sym ());
  (* Emit user-defined extern function declarations.  Two externs may bind
     the same C symbol (a plain and a `blocking` binding of one function, or
     two March names for it): declare it once, the first binding's signature
     winning as the preamble's does above, or the module fails to parse
     ("invalid redefinition of function"). *)
  List.iter (fun (ed : Tir.extern_decl) ->
      if not (Hashtbl.mem preamble_declared ed.ed_c_name) then begin
      Hashtbl.replace preamble_declared ed.ed_c_name ();
      (* A `raises` binding takes a hidden march_env* first param and returns the
         bare Ok payload (T of Result(T,E)); the call site wraps it into Ok/Err. *)
      let ret_llty =
        if ed.ed_raises then Llvm_ctx.llvm_ret_ty ctx (Llvm_calls.ok_payload_ty ed.ed_ret)
        else Llvm_ctx.llvm_ret_ty ctx ed.ed_ret in
      (* WebAssembly calls are signature-checked. Use the same representation
         as the call emitter for a user extern, including native scalars. *)
      let param_lltys =
        if is_wasm_target target then List.map (Llvm_ctx.llvm_ty ctx) ed.ed_params
        else List.map (fun _t -> "ptr") ed.ed_params in
      let param_lltys = if ed.ed_raises then "ptr" :: param_lltys else param_lltys in
      let params_str = String.concat ", " (List.mapi (fun i ty ->
          Printf.sprintf "%s %%%d" ty i) param_lltys) in
      Buffer.add_string out
        (Printf.sprintf "declare %s @%s(%s)\n" ret_llty ed.ed_c_name params_str)
      end
    ) externs;
  (* The range-checking wrappers ([ffi_int_shim_wanted]).  Internal, so each
     module or REPL fragment that calls one carries its own copy, and
     alwaysinline: the check is a shift pair and a compare at the call. Its
     parameters take the types call sites pass (llvm_ty), and it calls the C
     symbol with those, exactly as the direct call did. *)
  (* Declared for any extern: the `blocking` and `raises` call wrappers
     check an Int result inline (Llvm_calls.emit_int_range_check). *)
  if externs <> [] && not (Hashtbl.mem preamble_declared "march_ffi_int_range_panic") then
    Buffer.add_string out "declare void @march_ffi_int_range_panic(ptr, i64)\n";
  (* One wrapper per C symbol, for the same reason: its name is derived from
     the symbol, so a second binding of it would define it twice. *)
  let shims_defined : (string, unit) Hashtbl.t = Hashtbl.create 8 in
  List.iter (fun (ed : Tir.extern_decl) ->
      if ffi_int_shim_wanted ed
         && not (Hashtbl.mem shims_defined (ffi_int_shim_name ed)) then begin
      Hashtbl.replace shims_defined (ffi_int_shim_name ed) ();
        let tys = List.map (Llvm_ctx.llvm_ty ctx) ed.ed_params in
        let formals = String.concat ", " (List.mapi (fun i t -> Printf.sprintf "%s %%a%d" t i) tys) in
        let actuals = formals in
        let sym = ed.ed_c_name in
        let name_g = Printf.sprintf "@\"%s.name\"" (ffi_int_shim_name ed) in
        Buffer.add_string out (Printf.sprintf
          "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n\
           define internal i64 @%s(%s) alwaysinline {\n\
           entry:\n\
          \  %%r = call i64 @%s(%s)\n\
          \  %%t = shl i64 %%r, 1\n\
          \  %%n = ashr i64 %%t, 1\n\
          \  %%ok = icmp eq i64 %%n, %%r\n\
          \  br i1 %%ok, label %%good, label %%bad\n\
           bad:\n\
          \  call void @march_ffi_int_range_panic(ptr %s, i64 %%r)\n\
          \  ret i64 0\n\
           good:\n\
          \  ret i64 %%r\n\
           }\n"
          name_g (String.length sym + 1) sym
          (ffi_int_shim_name ed) formals sym actuals name_g)
      end) externs;
  (* Blocking-dispatch helpers, if any extern is `blocking`. *)
  if List.exists (fun (ed : Tir.extern_decl) -> ed.ed_blocking) externs then
    Buffer.add_string out
      "declare i64 @march_run_blocking_i(ptr, ptr, i32)\n\
       declare double @march_run_blocking_d(ptr, ptr, i32)\n";
  (* Error-protocol Ok/Err constructors, if any extern is `raises` (the call-site
     wrapper calls them; march_raise itself is called only from the C binding). *)
  if List.exists (fun (ed : Tir.extern_decl) -> ed.ed_raises) externs then
    Buffer.add_string out
      "declare ptr @march_ok(i64)\n\
       declare ptr @march_err(i64)\n\
       declare i64 @march_make_float(double)\n";
  preamble_declared

(* ── Program emission in three parts ─────────────────────────────────────
   [emit_module] is [prepass], then [emit_unit] once, then [emit_shared]
   (specs/plans/precompiled-stdlib-plan.md, S2).  With one unit the text is
   byte for byte what the single function emitted. *)

(** What emission needs to know about the whole program, computed before the
    first function body is emitted and not written afterwards. *)
type prepass = {
  p_module : Tir.tir_module;
  p_target : target_config;
  p_emit_main : bool;
  p_hot_reload : Hot_reload.config option;
  p_hr_names : Hot_reload.Name_table.t;
  p_impl_hashes : (string, string) Hashtbl.t;
  p_hr_sig_hashes : (string, string) Hashtbl.t;
  p_cap_attrib : (string * string) list;
  p_cap_decls : (string * string) list;
  p_cap_manifest : string option;
  (* The fact tables, held in an emitter context whose accumulators are never
     used: constructor info, the kind table, top-level function signatures,
     externs, native-vector parameters, hot-reload names and hashes.  A unit
     emits through [Llvm_ctx.unit_ctx p_facts]. *)
  p_facts : Llvm_ctx.ctx;
  (* The `%T = type { … }` lines of the unboxed aggregates, which every
     module that mentions them must declare. *)
  p_type_decls : string;
  p_mutual_groups : Tir.fn_def list list;
  p_mutual_fn_names : string list;
}

(** One unit's emitted IR, and what the program-level finaliser needs from
    its emission.  [emit_shared] reads units only through this record. *)
type unit_ir = {
  (* Globals and declares the bodies asked for as they were emitted: string
     constants, static closures, id caches, on-use declares. *)
  u_preamble : string;
  (* The function definitions and their aliases. *)
  u_body : string;
  (* Helpers emitted on demand: `$clo_wrap` trampolines, `__march_eq_*`,
     `__march_ifdispatch$*`. *)
  u_extra_fns : string;
  (* The constructor-name descriptor's definition ([Llvm_ctor_desc.flush]),
     "" when no site asked for it. *)
  u_ctor_desc : string;
  (* Every atom literal the bodies mention, hash and name. *)
  u_atom_names : (int64 * string) list;
  (* Only when a user `extern` binds one of the atom table's callers (their
     calls bypass [Llvm_builtins.mangle_extern]): the unit's text calls one. *)
  u_atom_table_scan : bool;
  (* Record shapes stamped with a deep drop ([Llvm_data.shape_drop_registrations]). *)
  u_rec_drops : (string * string * string) list;
  (* A hot patch's slot-id cells, name and global ([Llvm_ctx.hr_slot_id]). *)
  u_hr_so_slots : (string * string) list;
  (* The C symbols resolved through [Llvm_builtins.mangle_extern] by the
     time the unit was emitted, sorted. *)
  u_called_c_symbols : string list;
}

let prepass
    ?(fast_math=false) ?(pmap_threshold=1024) ?(target=Native)
    ?(hot_reload=None) ?(impl_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(remote_impl_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(remote_sig_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(hr_sig_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(emit_main=true)
    ?(cap_attrib=([] : (string * string) list))
    ?(cap_decls=([] : (string * string) list))
    ?(cap_manifest : string option)
    ?(k_table : Kind.table option)
    (m : Tir.tir_module) : prepass =
  (* type defs are threaded via ctx.type_defs (set below); reset the
     repr-consistency audit per module emission. *)
  Hashtbl.reset Llvm_ctx._repr_audit;
  (* Check 4 reads the recorded decisions back after emission. *)
  Llvm_ctx.repr_audit_forced := Tir_verify.enabled ();
  dbg_reset ();
  (* Capability markers: start each module emission with a clean slate so
     symbols recorded by a previous emission in the same process (tests,
     forge multi-entry checks) cannot leak into this module's markers. *)
  Llvm_builtins.reset_called_syms ();
  (* Hot Code Reload: intern the names of every reloadable (boundary) function
     into NAME_IDs for the dispatch table.
     Actor dispatch functions (e.g. Counter_dispatch) have no module prefix in
     TIR because lower.ml strips the top-level file-module name from all
     declarations (only nested submodule functions retain their prefix).
     We include every APP actor's *_dispatch function so that actor hot-reload
     works when the --hot-reload boundary is the file-level module.  A stdlib
     actor's is never a slot (owner decision 2026-09-30): a stdlib change is a
     toolchain change, deployed by restart, and a deploy must not pause or
     migrate the actor answering SWIM pings.  Decided by loader provenance,
     see [Hot_reload.is_slot_actor_dispatch]. *)
  (* The entry file's own top-level fns are bare-named too, and are slots
     when the prefix names the entry module (2026-10-01, see
     [Hot_reload.is_entry_file_slot]).  Program entries (`main`, `<Mod>.main`)
     never are: the running root frame must not be swapped
     ([Hot_reload.is_program_entry]).  All of it is [Hot_reload.is_slot_fn],
     the one predicate the driver's slot-hash fold uses too. *)
  let hr_names =
    match hot_reload with
    | None -> Hot_reload.Name_table.build []
    | Some cfg ->
      m.Tir.tm_fns
      |> List.filter_map (fun fn ->
           let n = fn.Tir.fn_name in
           if Hot_reload.is_slot_fn cfg n then Some n else None)
      |> Hot_reload.Name_table.build
  in
  let k_table = match k_table with Some t -> t | None -> Kind.of_module m in
  let ctx = Llvm_ctx.make_ctx ~fast_math ~pmap_threshold ~hot_reload ~hr_names
      ~wasm32:(is_wasm32 target)
      ~type_defs:m.Tir.tm_types ~k_table () in
  (* Patch .so: hide all non-exported symbols so intra-.so PLT calls prefer the
     .so's own definitions over same-named symbols in the server binary.  This
     is the compile-time complement to RTLD_DEEPBIND (which is Linux-only). *)
  let ctx = { ctx with Llvm_ctx.compile_so = not emit_main; hr_sig_hashes } in
  (* Distributed OTP L4: populate CAS hash maps for remote_ref_hashes constant folding. *)
  Hashtbl.iter (Hashtbl.replace ctx.Llvm_ctx.remote_impl_hashes) remote_impl_hashes;
  Hashtbl.iter (Hashtbl.replace ctx.Llvm_ctx.remote_sig_hashes)  remote_sig_hashes;
  (* Record shape metadata requires the native runtime (march_extras.c);
     the WASM runtime does not provide march_record_set_shape. *)
  ctx.Llvm_ctx.shape_meta <- not (is_wasm_target target);
  build_ctor_info ctx m;
  (* Register user-defined extern functions *)
  register_externs ctx m.Tir.tm_externs;
  List.iter (fun fn ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
        (List.map (fun (v : Tir.var) -> v.Tir.v_ty) fn.Tir.fn_params);
      if fn.Tir.fn_params = [] then
        Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true;
      (* Populate unqualified_fns: maps the unqualified suffix (e.g.
         "base64_encode") to the fully qualified name ("Crypto.base64_encode").
         Used to fix up cross-module ECallPtr calls where lower.ml left the
         function name unqualified.  First registration wins to avoid
         collisions between modules sharing an unqualified name.
         NOTE: we do NOT add the unqualified name to top_fns — that would
         shadow local variables with the same name (e.g. a boolean variable
         named "abs" would incorrectly resolve to @Math.abs).

         EXCLUDE interface-impl-mangled names ("Iface$Type.method", e.g.
         "Show$List.show" or a further-specialized "Show$List.show$List_Int")
         from this map (Wave 2 Task 1 — defense in depth for the
         println-of-list miscompile).  mono.ml now propagates the
         substitution when it enqueues a resolved impl, so a nested
         `show(x)` call inside `impl Show(List(a)) when Show(a)` should
         ALWAYS be resolved to the concrete impl (e.g. Show$Int.show) by
         mono before reaching llvm_emit.  If mono ever regresses and leaves
         a bare interface-method call unresolved again, this map must NOT
         silently rebind it to an arbitrary same-named impl (that was the
         actual bug — a bare `show` got hijacked to `Show$List.show`,
         the LIST impl applied to a raw element).  Detected by checking for
         a '$' before the LAST '.' — ordinary qualified names ("Crypto.
         base64_encode", "App.Core.b") never contain '$', so they are
         unaffected. *)
      (match String.rindex_opt fn.Tir.fn_name '.' with
       | Some i ->
         if not (Tir_names.is_iface_mangled fn.Tir.fn_name) then begin
           let unq = String.sub fn.Tir.fn_name (i+1)
                       (String.length fn.Tir.fn_name - i - 1) in
           if not (Hashtbl.mem ctx.Llvm_ctx.unqualified_fns unq) then begin
             Hashtbl.replace ctx.Llvm_ctx.unqualified_fns unq fn.Tir.fn_name
           end
         end
       | None -> ()))
    m.Tir.tm_fns;
  (* Identify mutual-TCO groups.  Functions in these groups are emitted as
     combined dispatch functions + thin wrappers — they must NOT also be
     emitted individually via emit_fn. *)
  let mutual_groups = Llvm_tco.find_mutual_tco_groups ctx m.Tir.tm_fns in
  let mutual_fn_names =
    List.concat_map (fun g -> List.map (fun fn -> fn.Tir.fn_name) g)
      mutual_groups
  in
  (* Native-vector TCO slot PRE-PASS (must run before ANY function body is
     emitted, including the mutual-TCO groups below, because a caller may be
     emitted before its callee).  Publishes [native_vec_param_idxs] — the SAME
     function [emit_fn] calls to build the slot, so the two cannot drift — to
     call sites via [ctx.native_vec_params].  Members of a mutual-TCO group are
     deliberately EXCLUDED: they are emitted by
     [Llvm_tco.emit_mutual_tco_group], which has no native vector slot arm, so
     their vector params stay `ptr` and may escape into a heap aggregate that
     then owns the box — a call site must NOT release those. *)
  List.iter (fun fn ->
      if List.mem fn.Tir.fn_name mutual_fn_names then ()
      else
        match native_vec_param_idxs fn with
        | [] -> ()
        | idxs -> Hashtbl.replace ctx.Llvm_ctx.native_vec_params fn.Tir.fn_name idxs)
    m.Tir.tm_fns;
  { p_module = m; p_target = target; p_emit_main = emit_main;
    p_hot_reload = hot_reload; p_hr_names = hr_names;
    p_impl_hashes = impl_hashes; p_hr_sig_hashes = hr_sig_hashes;
    p_cap_attrib = cap_attrib; p_cap_decls = cap_decls;
    p_cap_manifest = cap_manifest;
    p_facts = ctx;
    p_type_decls = Buffer.contents ctx.Llvm_ctx.preamble;
    p_mutual_groups = mutual_groups; p_mutual_fn_names = mutual_fn_names }

(** Emit one unit: [fns], and the mutual-TCO groups whose members they are. *)
let emit_unit ~emit_expr (p : prepass) (fns : Tir.fn_def list) : unit_ir =
  let ctx = Llvm_ctx.unit_ctx p.p_facts in
  let mutual_fn_names = p.p_mutual_fn_names in
  let in_unit : (string, unit) Hashtbl.t = Hashtbl.create (List.length fns) in
  List.iter (fun (fn : Tir.fn_def) -> Hashtbl.replace in_unit fn.Tir.fn_name ()) fns;
  let mutual_groups =
    List.filter (fun g ->
        List.exists (fun (fn : Tir.fn_def) -> Hashtbl.mem in_unit fn.Tir.fn_name) g)
      p.p_mutual_groups in
  (* Emit the combined function + wrappers for each mutual-TCO group.
     emit_expr is passed as a labeled callback (de-cycling move, Wave 3
     Task 6, chunk 2 — same pattern as Llvm_case.emit_case in Task 5). *)
  List.iter (Llvm_tco.emit_mutual_tco_group ~emit_expr ctx) mutual_groups;

  (* Skip emitting prelude wrapper functions whose runtime name is already
     declared in the preamble.  Only filter short unqualified names that map
     to march_* builtins — not user-defined qualified names like "CapDemo.main".
     Also skip functions that are members of a mutual-TCO group — those were
     already emitted (as wrappers) by emit_mutual_tco_group above. *)
  let preamble_declared = ["panic"; "panic_"; "todo_"; "unreachable_";
                           "println"; "print"; "print_stderr"; "io_read_line"; "read_line";
                           "io_read_byte"; "read_byte"] in
  let migrate_suffix = "_migrate_state" in
  let migrate_suffix_len = String.length migrate_suffix in
  List.iter (fun fn ->
      if List.mem fn.Tir.fn_name preamble_declared then ()
      else if List.mem fn.Tir.fn_name mutual_fn_names then ()
      else begin
        let fname = fn.Tir.fn_name in
        let flen = String.length fname in
        emit_fn ~emit_expr ctx fn;
        if String.ends_with ~suffix:Tir_names.actor_on_stop_suffix fname then begin
          let actor = String.sub fname 0 (flen - String.length Tir_names.actor_on_stop_suffix) in
          let alias = "__on_stop_" ^ String.map (fun c -> if c = '.' then '_' else c) actor in
          Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
            "@%s = alias void (ptr), ptr @%s\n" alias (Llvm_builtins.mangle_extern fname))
        end;
        (* Phase 5: for migrate_state functions, export a __migrate_<Actor>
           alias so march_reload.c can dlsym it without knowing the full
           mangled March name.
           Convention: fn counter_migrate_state inside mod MyApp →
             TIR name "MyApp.counter_migrate_state"
             → strip "_migrate_state" → "MyApp.counter"
             → last dot-component → "counter"
             → capitalize first letter → "Counter"
             → alias "@__migrate_Counter"
           The march_reload.c runtime forms the same name by stripping
           "_dispatch" from the ACTIVATE name "Counter_dispatch". *)
        (* DD step 6 (plan II.4.8): the generated message-migration wrapper
           `<actor>_migrate_msg__hcr` (Desugar_migrate) is exported as
           @__migrate_msg_<Actor>, found by march_reload.c the same way.  The
           runtime calls it as fn(old_msg, none) with two pointer-sized
           words; the alias carries the wrapper's own emitted types (a
           message is a ptr or a tagged i64, both integer-register words). *)
        if Tir_names.is_migrate_msg_wrapper_name fname then begin
          let sfx = Tir_names.migrate_msg_wrapper_suffix in
          let before = String.sub fname 0 (flen - String.length sfx) in
          let last = match String.rindex_opt before '.' with
            | None -> before
            | Some i -> String.sub before (i + 1) (String.length before - i - 1) in
          if last <> "" then begin
            let actor = String.capitalize_ascii last in
            let ret = Llvm_ctx.llvm_ret_ty ctx fn.Tir.fn_ret_ty in
            (* The bare type: parameter attributes (nonnull, ...) are not
               valid in an alias's function type. *)
            let bare t = match String.index_opt t ' ' with
              | Some i -> String.sub t 0 i | None -> t in
            let ps = List.map (fun (v : Tir.var) ->
                bare (Llvm_ctx.llvm_param_ty ~k_table:ctx.Llvm_ctx.k_table v.Tir.v_ty))
                fn.Tir.fn_params in
            Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
              "@__migrate_msg_%s = alias %s (%s), ptr @%s\n"
              actor ret (String.concat ", " ps) (Llvm_builtins.mangle_extern fname))
          end
        end;
        (* M10: the live-data check Desugar_migrate_check generates beside
           migrate_state, exported as @__migrate_check_<Actor> (ptr -> ptr:
           the old state in, a String verdict out) for march_reload.c. *)
        if Tir_names.is_migrate_check_name fname then begin
          let sfx = Tir_names.migrate_check_suffix in
          let before = String.sub fname 0 (flen - String.length sfx) in
          let last = match String.rindex_opt before '.' with
            | None -> before
            | Some i -> String.sub before (i + 1) (String.length before - i - 1) in
          if last <> "" then
            Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
              "@__migrate_check_%s = alias ptr (ptr), ptr @%s\n"
              (String.capitalize_ascii last) (Llvm_builtins.mangle_extern fname))
        end;
        if flen > migrate_suffix_len
           && String.sub fname (flen - migrate_suffix_len) migrate_suffix_len = migrate_suffix
        then begin
          (* Take the part before _migrate_state, then extract the last
             dot-separated component (strips module prefix), then capitalize
             the first letter to recover the actor name. *)
          let before_suffix = String.sub fname 0 (flen - migrate_suffix_len) in
          let last_component =
            match String.rindex_opt before_suffix '.' with
            | None   -> before_suffix
            | Some i -> String.sub before_suffix (i + 1)
                          (String.length before_suffix - i - 1)
          in
          if last_component <> "" then begin
            let actor_name =
              (String.uppercase_ascii (String.sub last_component 0 1))
              ^ (String.sub last_component 1 (String.length last_component - 1))
            in
            let alias_name   = "__migrate_" ^ actor_name in
            let llvm_fn_name = Llvm_builtins.mangle_extern fname in
            (* LLVM alias: same signature as migrate_state (ptr → ptr) *)
            Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
              "@%s = alias ptr (ptr), ptr @%s\n" alias_name llvm_fn_name)
          end
        end
      end
    ) fns;
  let ctor_desc = Buffer.create 256 in
  Llvm_ctor_desc.flush ctx ctor_desc;
  { u_preamble = Buffer.contents ctx.Llvm_ctx.preamble;
    u_body = Buffer.contents ctx.Llvm_ctx.buf;
    u_extra_fns = Buffer.contents ctx.Llvm_ctx.extra_fns;
    u_ctor_desc = Buffer.contents ctor_desc;
    u_atom_names =
      Hashtbl.fold (fun h n acc -> (h, n) :: acc) ctx.Llvm_ctx.atom_names [];
    u_atom_table_scan =
      atom_table_scans ~jit:false ctx.Llvm_ctx.extern_map
      && atom_table_scan_hit ~jit:false ctx;
    u_rec_drops = Llvm_data.shape_drop_registrations ctx;
    u_hr_so_slots =
      Hashtbl.fold (fun n g acc -> (n, g) :: acc) ctx.Llvm_ctx.hr_so_slots [];
    u_called_c_symbols =
      List.sort String.compare (Llvm_builtins.called_c_symbols ()) }

(** Emit what exists once per program around [units]' text: the target
    preamble and extern declares, the entry point and its registrations, the
    atom table, capability markers and the function table. *)
let emit_shared (p : prepass) (units : unit_ir list) : string =
  let m = p.p_module and target = p.p_target and emit_main = p.p_emit_main in
  let hot_reload = p.p_hot_reload and hr_names = p.p_hr_names in
  let impl_hashes = p.p_impl_hashes and hr_sig_hashes = p.p_hr_sig_hashes in
  let cap_attrib = p.p_cap_attrib and cap_decls = p.p_cap_decls in
  let cap_manifest = p.p_cap_manifest in
  (* Read for facts only; a unit's accumulators reach here through [unit_ir]. *)
  let facts = p.p_facts in
  let fn_table_wanted = ref false in
  let rec_drops =
    List.concat_map (fun u -> u.u_rec_drops) units |> List.sort compare in
  (* Symbols the units resolved, and those this function resolves itself
     (entry points, registrations). *)
  let is_called c =
    List.exists (fun u -> List.mem c u.u_called_c_symbols) units
    || Llvm_builtins.called_c_symbol c in
  let called_c_symbols () =
    List.sort_uniq String.compare
      (List.concat_map (fun u -> u.u_called_c_symbols) units
       @ Llvm_builtins.called_c_symbols ()) in
  (* Globals of the shared part that precede the units' own. *)
  let shared_globals = Buffer.create 1024 in
  (* Phase 9: in .so patch mode WITH hot-reload enabled, emit the file-static
     epoch cell into the preamble.  Static (private) linkage keeps it out of
     the global symbol table so multiple deployed .so files don't collide.
     @__march_init (exported) lets the reload server stamp the epoch after
     dlopen via dlsym(handle,"__march_init").
     Guard on hr_config <> None: a --compile-so build without --hot-reload
     must not export a spurious epoch entry point. *)
  if facts.Llvm_ctx.compile_so && hot_reload <> None then
    Buffer.add_string shared_globals
      "@__march_hcr_epoch = private global i32 0\n\
       declare void @march_dispatch_resolve_cell(ptr, ptr)\n";
  (* Hot Code Reload: IR run in @main (before user main spawns) that sizes the
     dispatch table and publishes each boundary function as its NATIVE baseline
     version. Each boundary fn's per-definition impl_hash (a Merkle root over its
     call graph + type usage, from the CAS) is emitted as a private NUL-terminated
     string global and passed to march_dispatch_publish so the runtime can match a
     hot-swap candidate against the running baseline. When no hash is known (e.g.
     a non-CAS build path) the baseline is published with a null impl_hash and the
     reload server stamps the real hash on activation; see runtime/march_dispatch.c. *)
  let hr_setup =
    match hot_reload with
    | None -> ""
    | Some _cfg ->
      let n = Hot_reload.Name_table.count hr_names in
      (* Emitted even with NO slots: a `--hot-reload` binary always runs its
         reload server (HCR_INFO, VERSIONS, TOPOLOGY, and a deploy tool that
         can connect and be told there is nothing to swap).  Since stdlib
         actors stopped being slots (2026-09-30), an app whose code all lives
         in the entry module has zero, and skipping this left it with no
         reload server at all: `forge deploy hot` could not even connect. *)
      begin
        let b = Buffer.create 256 in
        (* Dispatch slot IDs are 1-based: slot 0 is reserved as the "not set"
           sentinel in march_actor_meta.dispatch_name_id (0 = no HCR dispatch). *)
        Printf.bprintf b "  call void @march_dispatch_init(i32 %d)\n" (n + 1);
        Buffer.add_string b "  call void @march_dispatch_reserve_main()\n";
        List.iter (fun (fn : Tir.fn_def) ->
          match Hot_reload.Name_table.id_of hr_names fn.Tir.fn_name with
          | None -> ()
          | Some id0 ->
              let id = id0 + 1 in  (* shift to 1-based *)
              (* Emit the impl_hash (if known) as a private string global and
                 pass its ptr; otherwise fall back to a null baseline hash. *)
              let hash_arg =
                match Hashtbl.find_opt impl_hashes fn.Tir.fn_name with
                | Some h when String.length h > 0 ->
                  let g = Printf.sprintf "@.hr_hash%d" id in
                  Buffer.add_string shared_globals
                    (Printf.sprintf
                       "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
                       g (String.length h + 1) (Llvm_ctx.llvm_escape_string h));
                  Printf.sprintf "ptr %s" g
                | _ -> "ptr null"
              in
              (* The slot ABI hash (type signature + parameter borrow
                 modes, March_cas.Hash.hcr_sig_hash), NOT the type-only
                 RPC hash in remote_sig_hashes: forge's sig_hash gate
                 compares a patch's against this one. *)
              let sig_arg =
                match Hashtbl.find_opt hr_sig_hashes fn.Tir.fn_name with
                | Some h when String.length h > 0 ->
                  let sg = Printf.sprintf "@.hr_sighash%d" id in
                  Buffer.add_string shared_globals
                    (Printf.sprintf
                       "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
                       sg (String.length h + 1) (Llvm_ctx.llvm_escape_string h));
                  Printf.sprintf "ptr %s" sg
                | _ -> "ptr null"
              in
              Printf.bprintf b
                "  call i32 @march_dispatch_publish(i32 %d, ptr @%s, %s, %s, i8 0)\n"
                id (Llvm_builtins.mangle_extern fn.Tir.fn_name) hash_arg sig_arg;
              if String.ends_with ~suffix:"_dispatch" fn.Tir.fn_name then begin
                let actor = String.sub fn.Tir.fn_name 0 (String.length fn.Tir.fn_name - 9) in
                let stop = actor ^ Tir_names.actor_on_stop_suffix in
                if List.exists (fun (f : Tir.fn_def) -> f.fn_name = stop) m.Tir.tm_fns then
                  Printf.bprintf b
                    "  call void @march_dispatch_set_initial_on_stop(i32 %d, ptr @%s)\n"
                    id (Llvm_builtins.mangle_extern stop)
              end;
              (* Register name→ID mapping for the reload server. *)
              let name_g = Printf.sprintf "@.hr_name%d" id in
              Buffer.add_string shared_globals
                (Printf.sprintf
                   "%s = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
                   name_g (String.length fn.Tir.fn_name + 1)
                   (Llvm_ctx.llvm_escape_string fn.Tir.fn_name));
              Printf.bprintf b
                "  call void @march_dispatch_register_name(i32 %d, ptr %s)\n"
                id name_g
        ) m.Tir.tm_fns;
        (* Start the reload server if MARCH_HOT_RELOAD_SOCKET is set. *)
        Buffer.add_string shared_globals
          "@.hr_sock_env = private unnamed_addr constant [24 x i8] c\"MARCH_HOT_RELOAD_SOCKET\\00\"\n";
        Buffer.add_string b
          "  %hr_sock_ptr = call ptr @getenv(ptr @.hr_sock_env)\n\
          \  call void @march_reload_server_start(ptr %hr_sock_ptr)\n";
        Buffer.contents b
      end
  in

  let out = Buffer.create 8192 in
  emit_preamble ~target out;
  let preamble_declared = emit_extern_declares ~target facts out m.Tir.tm_externs in
  Buffer.add_string out p.p_type_decls;
  Buffer.add_buffer out shared_globals;
  List.iter (fun u -> Buffer.add_string out u.u_preamble) units;
  List.iter (fun u -> Buffer.add_string out u.u_body) units;

  (* Distributed OTP L4 — Compiler-emitted enroll/stub.
     Scan for functions whose name ends in "__rpc_stub".  For each one, emit
     string constants for the base function's impl_hash / sig_hash (if known
     from the CAS pipeline) and collect a march_remote_register call that goes
     inside @main, between march_remote_init() and march_spawn_main(). *)
  let stub_suffix = "__rpc_stub" in
  let stub_suffix_len = String.length stub_suffix in
  let stub_setup =
    let b = Buffer.create 256 in
    List.iteri (fun i (fn : Tir.fn_def) ->
      let name = fn.Tir.fn_name in
      let nlen = String.length name in
      if nlen > stub_suffix_len &&
         String.sub name (nlen - stub_suffix_len) stub_suffix_len = stub_suffix
      then begin
        let base = String.sub name 0 (nlen - stub_suffix_len) in
        match Hashtbl.find_opt facts.Llvm_ctx.remote_impl_hashes base,
              Hashtbl.find_opt facts.Llvm_ctx.remote_sig_hashes base with
        | Some impl_h, Some sig_h when String.length impl_h > 0 ->
          let mangled_stub = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern name) in
          let impl_esc = Llvm_ctx.llvm_escape_string impl_h in
          let sig_esc  = Llvm_ctx.llvm_escape_string sig_h in
          Printf.bprintf out
            "@.rpc_impl_%d = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
            i (String.length impl_h + 1) impl_esc;
          Printf.bprintf out
            "@.rpc_sig_%d = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
            i (String.length sig_h + 1) sig_esc;
          Printf.bprintf b
            "  call i32 @march_remote_register(ptr @.rpc_impl_%d, ptr @.rpc_sig_%d, ptr @%s)\n"
            i i mangled_stub
        | _ -> ()
      end
    ) m.Tir.tm_fns;
    Buffer.contents b
  in

  (* Find the entry: a bare "main", else the last "ModName.main" (the entry
     file's declarations are injected last into mod_decls, so its functions
     appear last in tm_fns).  [Tir_names.entry_main_of_names] is the one rule
     every backend and [Lower]'s launch call use. *)
  let main_fn_name =
    Tir_names.entry_main_of_names (List.map (fun (fn : Tir.fn_def) -> fn.Tir.fn_name) m.Tir.tm_fns) in

  (* Entry point: for native targets emit @main calling march_main + scheduler;
     for WASM browser target (Wasm32Unknown), emit exported island entry points
     that the JS runtime can call. *)
  (match target with
   | Wasm32Unknown ->
     (* For WASM islands, export the render/update functions.
        The island name is derived from the module name.
        The user's module must define render(state) and update(state, msg). *)
     (* Find a function by base name, handling mono suffixes like render$String.
        Only matches the user's own module (tm_name.suffix) or bare names —
        NOT functions from other modules like Vault.update. *)
     let find_fn suffix =
       List.find_opt (fun (fn : Tir.fn_def) ->
         let n = fn.Tir.fn_name in
         (* Strip monomorphization suffix (e.g. render$String → render) *)
         let base = match String.index_opt n '$' with
           | Some i -> String.sub n 0 i
           | None -> n
         in
         base = suffix ||
         base = m.Tir.tm_name ^ "." ^ suffix
       ) m.Tir.tm_fns
     in
     (* WASM's explicit export attribute preserves the browser entry points
        without making the linker retain unrelated public stdlib functions. *)
     let emit_island_export export_name march_fn_name params ret_ty =
       let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern march_fn_name) in
       let param_decls = String.concat ", " (List.mapi (fun i ty ->
           Printf.sprintf "%s %%%d" ty i) params) in
       let param_refs = String.concat ", " (List.mapi (fun i ty ->
           Printf.sprintf "%s %%%d" ty i) params) in
       Buffer.add_string out
         (Printf.sprintf "\ndefine dllexport %s @%s(%s) \"wasm-export-name\"=\"%s\" {\nentry:\n  %%r = call %s @%s(%s)\n  ret %s %%r\n}\n"
            ret_ty export_name param_decls export_name ret_ty mangled param_refs ret_ty)
     in
     (match find_fn "render" with
      | Some fn ->
        emit_island_export "march_island_render" fn.Tir.fn_name ["ptr"] "ptr"
      | None -> ());
     (match find_fn "update" with
      | Some fn ->
        emit_island_export "march_island_update" fn.Tir.fn_name ["ptr"; "ptr"] "ptr"
      | None -> ());
     (* march_island_init: if there's an init() function, export it;
        otherwise generate a stub that returns null (use SSR state). *)
     (match find_fn "init" with
      | Some fn ->
        let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern fn.Tir.fn_name) in
        Buffer.add_string out
          (Printf.sprintf "\ndefine dllexport ptr @march_island_init() \"wasm-export-name\"=\"march_island_init\" {\nentry:\n  %%r = call ptr @%s()\n  ret ptr %%r\n}\n" mangled)
      | None ->
        Buffer.add_string out
          "\ndefine dllexport ptr @march_island_init() \"wasm-export-name\"=\"march_island_init\" {\nentry:\n  ret ptr null\n}\n");
     (* Re-export march_alloc and march_free for JS glue *)
     Buffer.add_string out
       "\ndefine dllexport void @march_dealloc(ptr %p) \"wasm-export-name\"=\"march_dealloc\" {\nentry:\n  call void @march_free(ptr %p)\n  ret void\n}\n";
     Buffer.add_string out
       "\ndefine dllexport ptr @march_alloc_export(i64 %sz) \"wasm-export-name\"=\"march_alloc_export\" {\nentry:\n  %r = call ptr @march_alloc(i64 %sz)\n  ret ptr %r\n}\n";
     Buffer.add_string out
       "\ndefine dllexport ptr @march_string_lit_export(ptr %s, i64 %len) \"wasm-export-name\"=\"march_string_lit_export\" {\nentry:\n  %r = call ptr @march_string_lit(ptr %s, i64 %len)\n  ret ptr %r\n}\n";
     (* march_island_render_html: calls render + iolist_flatten, returns a flat String *)
     (match find_fn "render" with
      | Some fn ->
        let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern fn.Tir.fn_name) in
        Buffer.add_string out
          (Printf.sprintf "\ndeclare ptr @march_iolist_flatten(ptr)\ndeclare i32 @march_string_length_i32(ptr)\ndeclare ptr @march_string_data_ptr(ptr)\n\ndefine dllexport ptr @march_island_render_html(ptr %%state) \"wasm-export-name\"=\"march_island_render_html\" {\nentry:\n  %%iolist = call ptr @%s(ptr %%state)\n  %%str = call ptr @march_iolist_flatten(ptr %%iolist)\n  ret ptr %%str\n}\n\ndefine dllexport i32 @march_island_string_length(ptr %%str) \"wasm-export-name\"=\"march_island_string_length\" {\nentry:\n  %%r = call i32 @march_string_length_i32(ptr %%str)\n  ret i32 %%r\n}\n\ndefine dllexport ptr @march_island_string_data(ptr %%str) \"wasm-export-name\"=\"march_island_string_data\" {\nentry:\n  %%r = call ptr @march_string_data_ptr(ptr %%str)\n  ret ptr %%r\n}\n" mangled)
      | None -> ());
     (* march_island_msg_from_name: construct a Msg variant from its name string.
        Emits a chain of string comparisons for all zero-field (enum) Msg constructors.
        Variants with fields are not supported here — use JSON wire format instead. *)
     let msg_type_opt = List.find_opt (fun td ->
       match td with
       | Tir.TDVariant (name, _) ->
         (* Strip module prefix, e.g. "Counter.Msg" -> "Msg" *)
         let base = match String.rindex_opt name '.' with
           | Some i -> String.sub name (i+1) (String.length name - i - 1)
           | None -> name
         in
         (* Strip mono suffix like Msg$0 *)
         let base2 = match String.index_opt base '$' with
           | Some i -> String.sub base 0 i
           | None -> base
         in
         base2 = "Msg"
       | _ -> false
     ) m.Tir.tm_types in
     (match msg_type_opt with
      | Some (Tir.TDVariant (_, ctors)) ->
        (* Filter to enum constructors (no fields) *)
        let enum_ctors = List.filter (fun (_, fields) -> fields = []) ctors in
        if enum_ctors <> [] then begin
          let buf2 = Buffer.create 512 in
          (* Emit string constants for each constructor name *)
          List.iter (fun (name, _) ->
            (* Strip module prefix from ctor name *)
            let base_name = match String.rindex_opt name '.' with
              | Some i -> String.sub name (i+1) (String.length name - i - 1)
              | None -> name
            in
            Buffer.add_string buf2
              (Printf.sprintf "@.msg_name_%s = private constant [%d x i8] c\"%s\\00\"\n"
                 base_name (String.length base_name + 1) base_name)
          ) enum_ctors;
          Buffer.add_string buf2
            "\ndeclare i64 @march_string_eq(ptr, ptr)\n";
          Buffer.add_string buf2
            "\ndeclare i64 @march_poly_eq(ptr, ptr)\n";
          Buffer.add_string buf2
            "\ndefine dllexport ptr @march_island_msg_from_name(ptr %data, i32 %len) \"wasm-export-name\"=\"march_island_msg_from_name\" {\nentry:\n";
          (* Allocate a temporary string for the input *)
          Buffer.add_string buf2
            "  %ilen = sext i32 %len to i64\n  %tmp = call ptr @march_string_lit(ptr %data, i64 %ilen)\n";
          List.iteri (fun i (name, _) ->
            let base_name = match String.rindex_opt name '.' with
              | Some j -> String.sub name (j+1) (String.length name - j - 1)
              | None -> name
            in
            let nlen = String.length base_name in
            Buffer.add_string buf2
              (Printf.sprintf "  %%slit%d = call ptr @march_string_lit(ptr @.msg_name_%s, i64 %d)\n"
                 i base_name nlen);
            Buffer.add_string buf2
              (Printf.sprintf "  %%eq%d = call i64 @march_string_eq(ptr %%slit%d, ptr %%tmp)\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  %%b%d = icmp ne i64 %%eq%d, 0\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  br i1 %%b%d, label %%match%d, label %%next%d\n" i i i);
            Buffer.add_string buf2
              (Printf.sprintf "match%d:\n  %%cell%d = call ptr @march_alloc(i64 16)\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  %%tp%d = getelementptr i8, ptr %%cell%d, i64 8\n" i i);
            Buffer.add_string buf2
              (Printf.sprintf "  store i32 %d, ptr %%tp%d\n  ret ptr %%cell%d\nnext%d:\n" i i i i)
          ) enum_ctors;
          (* Default: return null (unknown message) *)
          Buffer.add_string buf2 "  ret ptr null\n}\n";
          Buffer.add_string out (Buffer.contents buf2)
        end
      | _ -> ());
     (* If there's a main function, still call it for module-level init *)
     (match main_fn_name with
      | Some name ->
        let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern name) in
        Buffer.add_string out
          (Printf.sprintf "\ndefine dllexport void @_start() \"wasm-export-name\"=\"_start\" {\nentry:\n  call void @%s()\n  ret void\n}\n" mangled)
      | None -> ())
   | _ ->
     (* Native / WASI: test-runner @main (when tm_tests populated) or standard @main.
        Suppressed when emit_main=false (--compile-so: patch shared library). *)
     if not emit_main && hot_reload <> None then begin
       (* Phase 9: exported init function so the reload server can stamp the epoch.
          Only emitted when --hot-reload is active; a plain --compile-so build
          without --hot-reload must not export a spurious epoch entry point. *)
       (* It also resolves the patch's slot-ID cells by name against the
          running table (Llvm_ctx.hr_slot_id), through @__march_hcr_resolve:
          the reload server calls __march_init after dlopen, before
          activating anything in the .so, and an activation that registers
          new slots calls __march_hcr_resolve again after publishing their
          names (march_hcr_unit.resolve_fn), so this image's calls to a
          function it introduces go through the new slot. *)
       let cells =
         List.concat_map (fun u -> u.u_hr_so_slots) units
         |> List.sort compare
       in
       let resolve = Buffer.create 256 in
       List.iteri (fun i (n, g) ->
         Printf.bprintf out "%s = private global i32 0\n" g;
         Printf.bprintf out
           "@.hr_slotname%d = private unnamed_addr constant [%d x i8] c\"%s\\00\"\n"
           i (String.length n + 1) (Llvm_ctx.llvm_escape_string n);
         (* resolve_cell leaves the cell alone (0: the direct path to this
            image's own copy) when the name is unknown, and stores a known
            name's id atomically: the image may already be running. *)
         Printf.bprintf resolve
           "  call void @march_dispatch_resolve_cell(ptr @.hr_slotname%d, ptr %s)\n" i g)
         cells;
       Buffer.add_string out
         ("\ndefine void @__march_hcr_resolve() {\nentry:\n"
          ^ Buffer.contents resolve
          ^ "  ret void\n}\n");
       Buffer.add_string out
         ("\ndefine void @__march_init(i32 %epoch) {\nentry:\n\
          \  store i32 %epoch, ptr @__march_hcr_epoch\n\
          \  call void @__march_hcr_resolve()\n"
          (* The patch's own closure capture-release and record shape drops,
             as main's prologue registers the base's: without them a closure
             type the patch introduces leaks its captures whenever it is
             released outside its apply.  The keys point into this image,
             which is never unloaded (march_dispatch_retain_image), so they
             stay valid.
             specs/progress/2026-10-13-hcr-patch-closures-not-in-drop-table.md *)
          ^ "  call void @march_clo_drops_register()\n"
          ^ "  ret void\n}\n"
          ^ clo_drop_registration
              ~rec_drops m);
       (* The slot ABI hash of every boundary function this patch defines,
          one "<name> <hash>\n" line each: the reload server records it as
          the activated version's sig_hash (runtime/march_reload.c,
          activate_items), so ABI_QUERY reports the RUNNING version's ABI
          after a deploy, not "(none)", and the next deploy's gate compares
          against it.  Covered by ACTIVATE7's signed digest of the bytes. *)
       let sig_lines = Buffer.create 256 in
       List.iter (fun (fn : Tir.fn_def) ->
           match Hot_reload.Name_table.id_of hr_names fn.Tir.fn_name,
                 Hashtbl.find_opt hr_sig_hashes fn.Tir.fn_name with
           | Some _, Some h when String.length h = 64 ->
             Printf.bprintf sig_lines "%s %s\n" fn.Tir.fn_name h
           | _ -> ())
         m.Tir.tm_fns;
       let tbl = Buffer.contents sig_lines in
       Printf.bprintf out
         "@__march_hcr_sigs = constant [%d x i8] c\"%s\\00\"\n"
         (String.length tbl + 1) (Llvm_ctx.llvm_escape_string tbl)
     end else
     if m.Tir.tm_tests <> [] then begin
       (* --test mode: emit a @main that calls the test harness.
          For each test fn we emit a string constant for its display name and
          call march_test_run(fn_ptr, name_ptr, setup_or_null).
          setup_all and per-test setup are optional and may not exist. *)
       let has_setup_all = List.exists (fun (fn : Tir.fn_def) ->
           fn.Tir.fn_name = Tir_names.setup_all_fn_name) m.Tir.tm_fns in
       let has_setup = List.exists (fun (fn : Tir.fn_def) ->
           fn.Tir.fn_name = Tir_names.setup_fn_name) m.Tir.tm_fns in
       (* Emit test name string constants directly to out (preamble was already
          flushed to out above, so ctx.preamble writes would be lost). *)
       List.iteri (fun i (_fn_name, display_name) ->
         (* Use the same escaper as intern_string (llvm_escape_string): percent-
            encodes every byte outside printable ASCII and encodes " as \22 and
            \ as \5C.  LLVM parses these three-byte forms back to one byte, so
            String.length display_name + 1 remains the correct array size.
            The previous ad-hoc escaper only handled '\n' → \0A, leaving literal
            " and \ in place; LLVM's C-string parser then interpreted them as
            escape sequences, collapsing two-byte sequences to one byte so the
            actual payload was shorter than nbytes, and clang rejected the IR
            with "constant expression type mismatch". *)
         let escaped = Llvm_ctx.llvm_escape_string display_name in
         let nbytes = String.length display_name + 1 in
         Printf.bprintf out
           "@.test_name_%d = private constant [%d x i8] c\"%s\\00\"\n"
           i nbytes escaped
       ) m.Tir.tm_tests;
       let buf2 = Buffer.create 1024 in
       Buffer.add_string buf2
         "\ndeclare void @march_process_argv_init(i32 %argc, ptr %argv_ptr)\n";
       Buffer.add_string buf2
         "define i32 @main(i32 %argc, ptr %argv_ptr) {\nentry:\n";
       Buffer.add_string buf2
         "  call void @march_process_argv_init(i32 %argc, ptr %argv_ptr)\n";
       Buffer.add_string buf2 "  call void @march_clo_drops_register()\n";
       Buffer.add_string buf2
         "  call void @march_test_init(i32 %argc, ptr %argv_ptr)\n";
       if has_setup_all then
         Buffer.add_string buf2
           (Printf.sprintf "  call void @march_test_setup_all(ptr @%s)\n"
              (Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern Tir_names.setup_all_fn_name)));
       let setup_arg = if has_setup then
         Printf.sprintf "ptr @%s" (Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern Tir_names.setup_fn_name))
       else "ptr null" in
       List.iteri (fun i (fn_name, _display_name) ->
         let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern fn_name) in
         Printf.bprintf buf2
           "  call void @march_test_run(ptr @%s, ptr @.test_name_%d, %s)\n"
           mangled i setup_arg
       ) m.Tir.tm_tests;
       Buffer.add_string buf2 "  %rc = call i32 @march_test_report()\n";
       Buffer.add_string buf2 "  ret i32 %rc\n}\n";
       Buffer.add_string buf2
         (clo_drop_registration ~rec_drops m);
       Buffer.add_buffer out buf2
     end else begin
       (match main_fn_name with
        | Some name ->
          let mangled = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern name) in
          (* [main] takes no parameters ([Desugar.check_main_signature]
             and [Typecheck_retire] reject any), which is [march_spawn_main]'s
             runtime ABI: a bare 0-argument, void-returning function pointer
             (runtime/march_runtime.c's [main_fn_green_thread]).  A
             parameterised entry spawned through it was a SIGBUS once; the
             0-arg thunk that supplied erased capabilities went with the
             `Cap`-parameter form of `main`. *)
          let spawn_target = Printf.sprintf "@%s" mangled in
          (* The function table (see fn_table_block): native targets only,
             the wasm runtime has no crash observers. *)
          let fn_table_setup =
            if is_wasm_target target then ""
            else begin
              fn_table_wanted := true;
              "  call void @march_fn_table_register(ptr @march_fn_table, \
               ptr @march_fn_table_len, ptr @march_text_end)\n"
            end in
          Buffer.add_string out
            (Printf.sprintf "\ndeclare void @march_process_argv_init(i32 %%argc, ptr %%argv_ptr)\n\
             declare void @march_spawn_main%s(ptr %%fn)\n\
             %s\
             define i32 @main(i32 %%argc, ptr %%argv_ptr) {\nentry:\n\
               call void @march_process_argv_init(i32 %%argc, ptr %%argv_ptr)\n\
               call void @march_clo_drops_register()\n\
             %s\
               call void @march_remote_init()\n\
             %s%s\
               call void @march_spawn_main%s(ptr %s)\n\
               call void @march_run_scheduler()\n\
               ret i32 0\n}\n" (if !pin_main then "_pinned" else "")
                (if fn_table_setup = "" then ""
                 else "declare void @march_fn_table_register(ptr, ptr, ptr)\n")
                fn_table_setup hr_setup stub_setup
                (if !pin_main then "_pinned" else "") spawn_target);
          Buffer.add_string out
            (clo_drop_registration ~rec_drops m)
        | None ->
          (* Library module with no user-defined main: emit a stub @main so
             clang can link a valid binary (forge build type-checks libraries). *)
          Buffer.add_string out
            "\ndefine i32 @main(i32 %argc, ptr %argv_ptr) {\nentry:\n  ret i32 0\n}\n")
     end);

  (* The @march_atom_to_string reverse table, after the units' on-demand
     helpers (a no-op unless the program calls one of the table's callers).
     Every body has been emitted, so the atom names are complete. *)
  List.iter (fun u -> Buffer.add_string out u.u_extra_fns) units;
  (let wanted =
     if atom_table_scans ~jit:false facts.Llvm_ctx.extern_map
     then List.exists (fun u -> u.u_atom_table_scan) units
     else List.exists is_called atom_table_callers in
   if wanted then begin
     let names : (int64, string) Hashtbl.t = Hashtbl.create 64 in
     List.iter (fun u ->
         List.iter (fun (h, n) -> Hashtbl.replace names h n) u.u_atom_names)
       units;
     Buffer.add_string out
       (atom_table_ir ~jit:false ~shape_meta:facts.Llvm_ctx.shape_meta names)
   end);
  List.iter (fun u -> Buffer.add_string out u.u_ctor_desc) units;

  (* An embedder can link C implementations beyond the small WASM runtime
     preamble. LLVM still needs a declaration for each referenced symbol,
     even when the linker will later discard the calling function. *)
  if is_wasm_target target then begin
    let declared = Hashtbl.copy preamble_declared in
    List.iter (fun (ed : Tir.extern_decl) ->
        Hashtbl.replace declared ed.ed_c_name ()) m.Tir.tm_externs;
    List.iter (fun (fn : Tir.fn_def) ->
        Hashtbl.replace declared
          (Llvm_builtins.c_symbol_of_march_name fn.Tir.fn_name) ()) m.Tir.tm_fns;
    called_c_symbols ()
    |> List.sort String.compare
    |> List.iter (fun symbol ->
        if not (Hashtbl.mem declared symbol) then
          Option.iter (fun signature ->
              Buffer.add_string out signature;
              Buffer.add_char out '\n')
            (Llvm_builtins.c_declare_signature symbol))
  end;

  (* Capability markers (specs/2026-08-03-forge-cap-audit-design.md §4.3, C).
     Derived from the C symbols the emitted code actually resolved through
     [Llvm_builtins.mangle_extern] — NOT from the declare preamble, which
     lists every builtin unconditionally and would mark every cap in every
     binary.  Emitted after the extra_fns flush so closure wrappers
     (fn-as-value, including builtins routed through closures) have finished
     mangling.  Pinned via @llvm.used so DCE/-dead_strip cannot drop them: a
     marker's absence must always mean "capability unused", never "optimizer
     removed it". *)
  (let caps =
     called_c_symbols ()
     |> List.filter_map March_caps.Cap_symbols.cap_of_symbol
     (* FFI is self-declaring: extern decls mean the module contains C code
        the cap analysis cannot see.  The audit renders IO.Foreign as a
        scope limitation, not a capability row (design §5.2) — but the
        marker must exist in the binary or a stripped-manifest binary could
        hide its foreign code entirely. *)
     |> (fun l ->
          if m.Tir.tm_externs = [] then l
          else
            "IO.Foreign"
            :: (if List.exists (fun (ed : Tir.extern_decl) -> ed.ed_blocking)
                     m.Tir.tm_externs
                then [ "IO.Foreign.Blocking" ] else [])
            @ l)
     |> List.sort_uniq String.compare
   in
   let mangle_cap c = String.map (fun ch -> if ch = '.' then '_' else ch) c in
   (* Per-module attribution (see cap_attrib.mli).  Computed pre-inline by the
      driver and handed in, because by the time we are here the inliner has
      already dissolved the module boundaries this needs.

      Filtered against [caps]: attribution is computed on the pre-opt TIR, so
      a call site that cprop/fold later proves dead would otherwise be
      reported as a capability the final binary does not have.  Intersecting
      guarantees the owner rows are a subset of the flat markers.

      A flat cap with no owner row is UNATTRIBUTED, not absent — indirect
      calls through closures have no statically known callee.  Consumers
      compute that difference themselves rather than reading a sentinel. *)
   let attrib =
     cap_attrib
     |> List.filter (fun (cap, owner) ->
            owner <> "" && List.mem cap caps)
     |> List.sort_uniq compare
   in
   let attributed_owners =
     List.sort_uniq compare (List.map snd attrib)
   in
   let decls_emitted =
     cap_decls
     |> List.filter (fun (_, owner) -> List.mem owner attributed_owners)
     |> List.sort_uniq compare
   in
   if caps <> [] then begin
     List.iter
       (fun cap ->
          Buffer.add_string out
            (Printf.sprintf "@__march_cap_%s = constant i8 1\n"
               (mangle_cap cap)))
       caps;
     (* Distinct prefix, NOT a longer @__march_cap_ name: the forge reader
        matches that prefix and takes the whole remainder as the cap path, so
        @__march_cap_IO_FileRead__BigLib would decode as a bogus capability
        named "IO_FileRead__BigLib".  "__march_capfrom_" shares no prefix with
        "__march_cap_" (they differ at the 12th character).  Cap paths never
        contain "__", so splitting the remainder on the FIRST "__" recovers
        (cap, owner) unambiguously.

        The OWNER is emitted verbatim — LLVM global names permit dots, and
        mangling them would be irreversible: a module named My_Mod and a
        nested module My.Mod would collide on one encoding. *)
     List.iter
       (fun (cap, owner) ->
          Buffer.add_string out
            (Printf.sprintf "@__march_capfrom_%s__%s = constant i8 1\n"
               (mangle_cap cap) owner))
       attrib;
     (* Declared needs, per module.  Same encoding, separate prefix: with
        both channels in the artifact, `forge cap inspect --strict` can
        re-check the capability ceiling on a binary it did not build, which
        the attribution channel alone cannot do (it shows what a module USES,
        never what it PROMISED).  Emitted only for modules that actually have
        attributed use, so this stays proportional to the report rather than
        to the program's module count. *)
     List.iter
       (fun (cap, owner) ->
          Buffer.add_string out
            (Printf.sprintf "@__march_capdecl_%s__%s = constant i8 1\n"
               (mangle_cap cap) owner))
       decls_emitted
   end;
   (* Declared path-scope manifest (specs/todos/2026-08-04-path-scope-
      followups.md): MARCHCAP\x01 <u32 le length> <json>, the blob
      forge/lib/cap_binary.ml scans for.  Only present when some filesystem
      declaration carries a scope, so an unscoped program's IR is unchanged.
      The symbol prefix "__march_capscope_" differs from the flat-marker
      prefix "__march_cap_" at the 12th character, so the marker reader
      cannot decode it as a capability named "manifest". *)
   let manifest_ref =
     match cap_manifest with
     | None -> []
     | Some json ->
       let len = String.length json in
       let blob =
         "MARCHCAP\x01"
         ^ String.init 4 (fun i -> Char.chr ((len lsr (8 * i)) land 0xff))
         ^ json
       in
       let esc = Buffer.create (String.length blob * 2) in
       String.iter
         (fun c ->
            let k = Char.code c in
            if k >= 0x20 && k < 0x7f && c <> '"' && c <> '\\' then
              Buffer.add_char esc c
            else Buffer.add_string esc (Printf.sprintf "\\%02X" k))
         blob;
       Buffer.add_string out
         (Printf.sprintf
            "@__march_capscope_manifest = constant [%d x i8] c\"%s\"\n"
            (String.length blob) (Buffer.contents esc));
       [ "ptr @__march_capscope_manifest" ]
   in
   let refs =
     (if caps = [] then []
      else
        List.map
          (fun cap -> Printf.sprintf "ptr @__march_cap_%s" (mangle_cap cap))
          caps
        @ List.map
            (fun (cap, owner) ->
               Printf.sprintf "ptr @__march_capfrom_%s__%s" (mangle_cap cap)
                 owner)
            attrib
        @ List.map
            (fun (cap, owner) ->
               Printf.sprintf "ptr @__march_capdecl_%s__%s" (mangle_cap cap)
                 owner)
            decls_emitted)
     @ manifest_ref
   in
   if refs <> [] then
     Buffer.add_string out
       (Printf.sprintf
          "@llvm.used = appending global [%d x ptr] [%s], section \
           \"llvm.metadata\"\n"
          (List.length refs) (String.concat ", " refs)));

  if !fn_table_wanted then begin
    let tir_names : (string, string) Hashtbl.t = Hashtbl.create 256 in
    List.iter (fun (fn : Tir.fn_def) ->
        Hashtbl.replace tir_names (Llvm_builtins.mangle_extern fn.Tir.fn_name) fn.Tir.fn_name)
      m.Tir.tm_fns;
    Buffer.add_string out
      (fn_table_block (Buffer.contents out) (Hashtbl.find_opt tir_names))
  end;
  Llvm_ctx.repr_audit_report ();
  (if Tir_verify.enabled () then
     match check4_findings facts m with
     | [] -> ()
     | fs -> raise (Tir_verify.Failed ("llvm-emit", fs)));
  if !debug_info then begin
    Buffer.add_string out (dbg_module_block ());
    attach_call_dbg (Buffer.contents out)
  end else
    Buffer.contents out

let emit_module ~emit_expr
    ?fast_math ?pmap_threshold ?target ?hot_reload ?impl_hashes
    ?remote_impl_hashes ?remote_sig_hashes ?hr_sig_hashes ?emit_main
    ?cap_attrib ?cap_decls ?cap_manifest ?k_table
    (m : Tir.tir_module) : string =
  let p =
    prepass ?fast_math ?pmap_threshold ?target ?hot_reload ?impl_hashes
      ?remote_impl_hashes ?remote_sig_hashes ?hr_sig_hashes ?emit_main
      ?cap_attrib ?cap_decls ?cap_manifest ?k_table m in
  emit_shared p [ emit_unit ~emit_expr p m.Tir.tm_fns ]
