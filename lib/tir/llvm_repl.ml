(** REPL / JIT-fragment LLVM emission: the five per-fragment emitters
    ([emit_repl_expr], [emit_repl_decl], [emit_repl_fn],
    [emit_repl_fn_with_closure_slot], [emit_fns_fragment]) plus their shared
    helpers ([repl_slot_info] and the slot/global bridge builders).

    Wave 3 Task 7 (chunk 2) split: moved verbatim out of [llvm_emit.ml] —
    same discipline as the Wave 3 Task 5/6 splits.

    De-cycling: every emitter here needs [Llvm_emit.emit_expr] (the core
    recursive expression emitter, which — per the task brief — stays in
    [llvm_emit.ml], the one piece excluded from this split) to compute its
    fragment body, so [~emit_expr] is threaded through as a labeled callback,
    same pattern as [Llvm_toplevel.emit_fn]/[emit_module] (this task) and
    [Llvm_case.emit_case] (Task 5) / [Llvm_tco.emit_mutual_tco_group]
    (Task 6). Each emitter also calls [Llvm_toplevel.emit_fn] (to compile its
    helper/extern fn list before the fragment body) and threads the SAME
    [~emit_expr] through to it — a plain forward qualified reference, not a
    second callback, since the dependency direction is llvm_repl.ml →
    llvm_toplevel.ml (one-directional: [emit_module] never calls any REPL
    emitter, confirmed by grep at move time) and [Llvm_toplevel] does not
    depend on this module. [Llvm_toplevel.build_ctor_info] /
    [Llvm_toplevel.fn_declare_str] / [Llvm_toplevel.emit_preamble] are
    likewise forward qualified references, not callbacks.

    B12 PINNED BEHAVIOR: every emitter builds its own [ctx] via
    [Llvm_ctx.make_ctx ~type_defs:types ()] scoped to the fragment's own
    [types] argument — never a shared/global type-def table — so each REPL
    fragment sees exactly the type representations known at ITS compile
    time, not a later or earlier fragment's. Preserved verbatim; the
    per-fragment [make_ctx] calls below are unchanged from before the move.

    B11 PINNED BEHAVIOR: [emit_repl_expr]/[emit_repl_decl] append
    [ctx.extra_fns] to their output (the closure-wrapper buffer) — dropping
    it would silently omit `$clo_wrap` definitions referenced by the
    fragment. Preserved verbatim (see each emitter's own comment). *)

(** Tracks REPL globals across fragments. Each entry:
    (llvm_name, llvm_type_string).  Example: ("repl_x", "ptr")
    Dead code, carried verbatim from [llvm_emit.ml] (Wave 3 Task 7 move):
    grepped at move time, no caller anywhere in the tree — see
    specs/todos.md filing. *)
type repl_globals = (string * string) list ref

let emit_repl_globals_decl (buf : Buffer.t) (globals : (string * string) list) =
  List.iter (fun (name, ty) ->
    Printf.bprintf buf "@%s = external global %s\n" name ty
  ) globals

(** A REPL variable slot: the persistent index into [march_repl_slots].
    [rs_bare] is the bare variable name (e.g. "x", "fib").
    [rs_slot] is the slot index passed to @march_repl_get / @march_repl_set.
    [rs_ty]   is the TIR type, used to pick the right bit-conversion. *)
type repl_slot_info = { rs_bare : string; rs_slot : int; rs_ty : Tir.ty }

(** Emit bridge alloca+call pairs for each prev_slot into the current function
    entry block, and register the alloca in [ctx.var_slot].
    Uses @march_repl_get(i64 slot) so no LLVM external globals are needed —
    values live in a single persistent C array that survives .so reloads. *)
let emit_prev_slot_bridges ?(borrow = false) ctx (prev_slots : repl_slot_info list) =
  List.iter (fun si ->
    let llty = Llvm_ctx.llvm_ty ctx si.rs_ty in
    let raw  = Llvm_ctx.fresh ctx "slot" in
    Printf.bprintf ctx.Llvm_ctx.buf "  %%%s.addr = alloca %s\n" si.rs_bare llty;
    Printf.bprintf ctx.Llvm_ctx.buf "  %s = call i64 @march_repl_get(i64 %d)\n" raw si.rs_slot;
    let converted = match si.rs_ty with
      | Tir.TInt | Tir.TBool | Tir.TUnit -> raw
      | Tir.TFloat ->
        let ft = Llvm_ctx.fresh ctx "fv" in
        Printf.bprintf ctx.Llvm_ctx.buf "  %s = bitcast i64 %s to double\n" ft raw;
        ft
      | _ ->
        let pt = Llvm_ctx.fresh ctx "pv" in
        Printf.bprintf ctx.Llvm_ctx.buf "  %s = inttoptr i64 %s to ptr\n" pt raw;
        (* RC contract: a slot is a LONG-LIVED reference, read an unbounded
           number of times across an unbounded number of later fragments for
           the rest of the REPL session — the same shape as
           march_signal_drain's watcher table (runtime/march_runtime.c), not
           the map/fold builtins' transfer-once-consume-once one. march_repl_get
           itself does no RC bookkeeping (it is untyped at the C level and
           cannot tell a heap pointer from a raw Int/Bool/Float bit pattern —
           slots store scalars UNTAGGED, unlike March's usual tagged-immediate
           convention, so a blind IS_HEAP_PTR-gated incrc inside the C
           function would misfire on an ordinary integer whose bit pattern
           happens to look pointer-shaped). The incrc belongs here instead,
           where the static [Tir.ty] is known and this branch is reached only
           for genuinely heap-typed slots. Hands the reader its OWN reference
           so the fragment's own Perceus-inserted decrefs balance correctly
           without disturbing the slot's permanent hold — mirrors
           march_signal_drain's per-delivery incrc before calling through a
           long-held watcher closure. *)
        (* [borrow] (the remote shell, repl_jit.ml [shell_compile]): no
           increment.  Perceus treats every slot variable as BORROWED in the
           fragment's main ([Perceus.perceus ~repl_vars]): it never releases
           one and increments it itself before any owned use, so nothing
           ever balanced this increment and every input leaked one count on
           every heap binding of its session, which then outlived the
           session (specs/progress/2026-10-08-shell-slot-and-drop-leaks.md).
           The slot's own reference covers the fragment's lifetime: a slot
           is released only when its session ends, after its last input
           has finished (runtime/march_shell.c keeps a session's values when
           an input could not be stopped). *)
        if not borrow then
          Printf.bprintf ctx.Llvm_ctx.buf "  call void @march_incrc(ptr %s)\n" pt;
        pt
    in
    Printf.bprintf ctx.Llvm_ctx.buf "  store %s %s, ptr %%%s.addr\n" llty converted si.rs_bare;
    Hashtbl.replace ctx.Llvm_ctx.var_slot si.rs_bare si.rs_bare
  ) prev_slots

(** Is a value of [ty] held in a slot as a heap reference (vs. raw scalar
    bits)?  Slots store Int/Bool/Unit untagged and Float as its raw IEEE-754
    bits (see [emit_prev_slot_bridges]); everything else is a pointer. *)
let slot_holds_heap_ref (ty : Tir.ty) =
  match ty with
  | Tir.TInt | Tir.TBool | Tir.TUnit | Tir.TFloat -> false
  | _ -> true

(** Emit a store of [result] (LLVM value of type [llty]) into slot [slot_idx]
    via @march_repl_set.  Converts non-i64 values to i64 bits first.

    Releasing the slot's OLD value.  A slot is genuinely OVERWRITTEN, not
    merely first-written, for the "v" magic slot (the last-expression-value
    binding, reused across every subsequent REPL expression per repl_jit.ml's
    alloc_slot logic) — each new expression's result replaces whatever "v"
    held before, and an old heap value needs releasing or it is retained
    forever with no name left pointing at it.  march_repl_get/@march_repl_set
    themselves stay untyped and RC-blind (see emit_prev_slot_bridges' doc
    comment on why the incrc/decrc calls live at these call sites instead of
    inside the C functions).

    The release must be decided on the OLD value's type, which [prev_slots]
    records, not the new one's — "v" changes type from one expression to the
    next.  Until 2026-09-24 this decrc'd the old word whenever the NEW result
    was heap-typed, trusting march_decrc's IS_HEAP_PTR guard to skip scalars.
    That guard only rejects odd and small words: a Float's raw bits (3.5 =
    0x400C000000000000) are even, large and positive, so `get_float(a, 0)`
    followed by any heap-returning expression dereferenced the double as a
    header and SIGSEGV'd the REPL.  It also leaked the old heap value
    whenever the new result was a scalar.

    A slot with no [prev_slots] entry has never been written by THIS
    session, so there is nothing of ours to release and no decrc is emitted.
    Do not assume such a slot reads as zero: [march_repl_slots] is a static
    array in the runtime .so, which stays mapped for the life of the process,
    and a new session's [alloc_slot] restarts at 0.  A slot therefore still
    holds whatever an EARLIER session in the same process last stored there
    (a dangling pointer to freed memory, or a Float's raw bits) — the
    run_codegen suite runs many sessions in one process, and decrc'ing that
    stale word SIGSEGV'd `stdlib List.length via precompile` right after the
    closure-leak case filled slot 0.

    A plain `let x = ...` binding gets a FRESH slot per repl_jit.ml's
    alloc_slot (never reused across distinct declarations), so the release
    is a harmless no-op there — but see the note filed in specs/todos.md:
    REBINDING a name (`let x = 5` then later `let x = "hi"`) abandons the OLD
    slot's heap value with nothing ever releasing it, a separate,
    pre-existing leak this does not address. *)
let emit_store_to_slot ?(prev_slots : repl_slot_info list = []) ctx
    (slot_idx : int) (result : string) (tir_ty : Tir.ty) =
  let old_is_heap =
    match List.find_opt (fun si -> si.rs_slot = slot_idx) prev_slots with
    | Some si -> slot_holds_heap_ref si.rs_ty
    | None -> false
  in
  if old_is_heap then begin
    let old_raw = Llvm_ctx.fresh ctx "slot_old" in
    Printf.bprintf ctx.Llvm_ctx.buf "  %s = call i64 @march_repl_get(i64 %d)\n" old_raw slot_idx;
    let old_pt = Llvm_ctx.fresh ctx "slot_oldp" in
    Printf.bprintf ctx.Llvm_ctx.buf "  %s = inttoptr i64 %s to ptr\n" old_pt old_raw;
    Printf.bprintf ctx.Llvm_ctx.buf "  call void @march_decrc(ptr %s)\n" old_pt
  end;
  let bits = match tir_ty with
    | Tir.TInt ->
      (* The fragment's Int result is a bare register value (lazy
         normalisation, [Llvm_ctx.emit_wrap_int63]); the slot is read by
         the C side (printing, later fragments), so normalise it here. *)
      Llvm_ctx.emit_wrap_int63 ctx result
    | Tir.TBool | Tir.TUnit -> result
    | Tir.TFloat ->
      let bt = Llvm_ctx.fresh ctx "fb" in
      Printf.bprintf ctx.Llvm_ctx.buf "  %s = bitcast double %s to i64\n" bt result;
      bt
    | _ ->
      let pt = Llvm_ctx.fresh ctx "pb" in
      Printf.bprintf ctx.Llvm_ctx.buf "  %s = ptrtoint ptr %s to i64\n" pt result;
      pt
  in
  Printf.bprintf ctx.Llvm_ctx.buf "  call void @march_repl_set(i64 %d, i64 %s)\n" slot_idx bits

(** Emit thin module-level loader functions for each prior REPL slot so that
    named function bodies compiled via [emit_repl_fn] /
    [emit_repl_fn_with_closure_slot] can reference prior let-bindings as
    zero-arg calls "@<name>()".  Each loader calls @march_repl_get and returns
    the value in the correct LLVM type.  [ctx.top_fn_ret_ty] is updated so the
    AVar handler at the call site uses the matching return type.
    Writing to [ctx.buf] (not [ctx.extra_fns]) so the definitions appear even
    in [emit_repl_fn] which does not include extra_fns in its output. *)
let emit_slot_loader_fns ctx (prev_slots : repl_slot_info list) =
  List.iter (fun (si : repl_slot_info) ->
    match si.rs_ty with
    | Tir.TUnit -> ()  (* unit slots carry no meaningful value; skip *)
    | ty ->
      let fname  = Llvm_ctx.llvm_name si.rs_bare in
      let ret_ty = Llvm_ctx.llvm_ret_ty ctx ty in
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty si.rs_bare ty;
      (* Let the EApp/ECallPtr paths route calls to this binding through the
         loader (closure dispatch) instead of direct-calling an extern @<name>
         — the direct path's unknown-fn fallback would `declare` the symbol
         this loader defines, an invalid redefinition within the module. *)
      Hashtbl.replace ctx.Llvm_ctx.repl_slot_fns si.rs_bare ();
      let (conv_instr, retval) = match ty with
        | Tir.TInt | Tir.TBool -> ("", "%raw")
        | Tir.TFloat -> ("  %fv = bitcast i64 %raw to double\n", "%fv")
        | _ ->
          (* Same RC contract as emit_prev_slot_bridges' heap-typed branch
             above — this is a SEPARATE read site for the same slot (a prior
             REPL binding referenced from inside a later fragment's function
             body, as a zero-arg call, rather than bridged directly into the
             fragment's entry block), so it needs its own incrc. *)
          ("  %pv = inttoptr i64 %raw to ptr\n  call void @march_incrc(ptr %pv)\n", "%pv")
      in
      (* `internal` linkage is load-bearing, not cosmetic.  This loader is
         named after the BARE binding (`@fib`), and when that binding is a
         REPL `fn` an earlier fragment already emitted the real
         `define i64 @fib(i64)` under the very same symbol.  Every reference
         to it is inside this same module, so keeping it module-local costs
         nothing — and it is the only thing that keeps the two definitions
         from colliding.

         Under the clang backend each fragment is its own .so, so the
         collision was invisible (the local definition won within the .so).
         Under MARCH_JIT_BACKEND=orc all fragments share ONE LLJIT
         JITDylib, where a second external definition of `_fib` is a hard
         "duplicate definition of symbol" error from addIRModule — and
         re-emitting `@fib()` in each later fn fragment would collide with
         itself as well.  `internal` symbols are module-local and never
         enter the JITDylib symbol table, so neither collision can arise. *)
      Printf.bprintf ctx.Llvm_ctx.buf
        "\ndefine internal %s @%s() {\nentry:\n  %%raw = call i64 @march_repl_get(i64 %d)\n%s  ret %s %s\n}\n"
        ret_ty fname si.rs_slot conv_instr ret_ty retval
  ) prev_slots

(** Emit bridge alloca+load+store pairs for each prev_global into the current
    function entry block, and register the slot in [ctx.var_slot].
    This lets the body refer to REPL globals via the normal alloca load path.
    LLVM's mem2reg/SROA eliminates the extra instructions. *)
let emit_prev_global_bridges ctx (prev_globals : (string * string) list) =
  List.iter (fun (gname, llty) ->
    (* gname is "repl_N_<bare>" by construction in repl_jit (N = fragment number).
       Strip the "repl_N_" prefix to recover the bare variable name. *)
    let bare =
      let len = String.length gname in
      if len > 5 && String.sub gname 0 5 = "repl_" then begin
        let i = ref 5 in
        while !i < len && gname.[!i] >= '0' && gname.[!i] <= '9' do incr i done;
        if !i < len && gname.[!i] = '_' then
          String.sub gname (!i + 1) (len - !i - 1)
        else
          String.sub gname 5 (len - 5)  (* fallback: old "repl_<bare>" format *)
      end else gname
    in
    let tmp = Llvm_ctx.fresh ctx "br" in
    Printf.bprintf ctx.Llvm_ctx.buf "  %%%s.addr = alloca %s\n" bare llty;
    Printf.bprintf ctx.Llvm_ctx.buf "  %s = load %s, ptr @%s\n" tmp llty gname;
    Printf.bprintf ctx.Llvm_ctx.buf "  store %s %s, ptr %%%s.addr\n" llty tmp bare;
    Hashtbl.replace ctx.Llvm_ctx.var_slot bare bare
  ) prev_globals

(* [register_drops]: register this fragment's closure and actor releases
   ([Drop.run]'s [$clodrop$]/[$actordrop$]) before any of its code runs, as a
   program's main does ([Llvm_toplevel.clo_drop_registration]).  Without it a
   closure the fragment built and released through its function type freed
   its cell and leaked every capture: one closure per call of
   `List.filter`'s shape, whose local `go` captures the predicate.  A
   fragment's code is never unloaded, so the registered pointers stay valid.
   Emits the registration call into [ctx.buf] (the entry block being
   written) and returns the module-level text that defines it. *)
let emit_drop_registration ctx ~(register_drops : bool) ~(pseudo_mod : Tir.tir_module)
    (entry_fn : Tir.fn_def) : string =
  if not register_drops then ""
  else begin
    Printf.bprintf ctx.Llvm_ctx.buf "  call void @march_clo_drops_register()\n";
    Llvm_toplevel.clo_drop_registration
      { pseudo_mod with tm_fns = pseudo_mod.Tir.tm_fns @ [ entry_fn ] }
  end

(** Emit a REPL expression as a standalone .ll fragment.
    Returns textual LLVM IR with a function [@repl_<n>] that computes
    and returns the expression result.
    [prev_slots] are the persistent variable slots from earlier REPL inputs.
    [fns] are any helper functions the expression depends on.
    [store_as_slot] if Some k, also stores the result to slot k via
    @march_repl_set so later fragments can read it as "v". *)
let emit_repl_expr ~emit_expr ?(fast_math=false) ~(n : int) ~(ret_ty : Tir.ty)
    ~(prev_slots : repl_slot_info list)
    ~(fns : Tir.fn_def list)
    ?(extern_fns : Tir.fn_def list = [])
    ?(store_as_slot : int option = None)
    ?(borrow_slots = false)
    ?(slot_drop_fn : string option)
    ?(register_drops = false)
    ?(session_wraps : Llvm_ctx.session_wraps option)
    ~(types : Tir.type_def list)
    (body : Tir.expr) : string =
  let ctx = Llvm_ctx.make_ctx ~fast_math ~repl:true ~type_defs:types () in
  ctx.Llvm_ctx.session_wraps <- session_wraps;
  let pseudo_mod : Tir.tir_module = { tm_name = "repl"; tm_types = types; tm_fns = fns; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  Llvm_toplevel.build_ctor_info ctx pseudo_mod;
  List.iter (fun fn ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) fn.Tir.fn_params);
      if fn.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true) fns;
  (* Register pre-compiled extern functions so EApp generates direct calls.
     [top_fn_param_tys] matters for a function passed as a VALUE: its
     [$clo_wrap] trampoline must follow the definition's arity, not the
     uncurried use-site type (`Map.int_cmp` takes one Int and returns a
     closure, used as `Int -> Int -> Bool`); without it a lookup that
     called the comparator crashed (specs/progress/2026-11-11-repl-map-
     named-comparator-crash.md). *)
  List.iter (fun fn ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) fn.Tir.fn_params);
      if fn.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true) extern_fns;
  List.iter (Llvm_toplevel.emit_fn ~emit_expr ctx) fns;
  let ret_llty = Llvm_ctx.llvm_ty ctx ret_ty in
  let fname = Printf.sprintf "repl_%d" n in
  Printf.bprintf ctx.Llvm_ctx.buf "\ndefine %s @%s() {\nentry:\n" ret_llty fname;
  let registration =
    emit_drop_registration ctx ~register_drops ~pseudo_mod
      { Tir.fn_name = fname; fn_params = []; fn_ret_ty = ret_ty;
        fn_body = body; fn_kind = Tir.FnNormal } in
  emit_prev_slot_bridges ~borrow:borrow_slots ctx prev_slots;
  let (actual_ty, result) = emit_expr ctx body in
  let result' = Llvm_ctx.coerce ctx actual_ty result ret_llty in
  (* An Int result is a BARE register value under lazy normalisation
     ([Llvm_ctx.emit_wrap_int63]); the host prints what this fragment
     returns, so normalise it here (the slot store below does the same for
     its own copy). *)
  let result' =
    if ret_ty = Tir.TInt && ret_llty = "i64"
    then Llvm_ctx.emit_wrap_int63 ctx result'
    else result'
  in
  (* Store result to the persistent "v" slot so later fragments can read it. *)
  (match store_as_slot with
   | None -> ()
   | Some k -> emit_store_to_slot ~prev_slots ctx k result' ret_ty);
  (* [slot_drop_fn]: this fragment's release for the value it stored (a
     deep drop, [Drop.run]'s), registered for the slot, so the end of the
     session releases the whole value rather than its top cell, and leaves a
     scalar slot (raw Int bits, a Float's IEEE bits) alone.  The fragment's
     code stays loaded for the life of the process. *)
  let drop_decl = match store_as_slot, slot_drop_fn with
    | Some k, Some f when slot_holds_heap_ref ret_ty ->
      Printf.bprintf ctx.Llvm_ctx.buf "  call void @march_repl_set_drop(i64 %d, ptr @%s)\n"
        k (Llvm_builtins.mangle_extern f);
      "declare void @march_repl_set_drop(i64, ptr)\n"
    | _ -> "" in
  Printf.bprintf ctx.Llvm_ctx.buf "  ret %s %s\n}\n" ret_llty result';
  let out = Buffer.create 4096 in
  Llvm_toplevel.emit_preamble ~repl:true out;
  Buffer.add_string out drop_decl;
  Buffer.add_string out registration;
  (* Declare pre-compiled functions so LLVM IR is valid even without definitions *)
  List.iter (fun fn -> Buffer.add_string out (Llvm_toplevel.fn_declare_str fn ^ "\n")) extern_fns;
  Buffer.add_buffer out ctx.Llvm_ctx.preamble;
  Buffer.add_buffer out ctx.Llvm_ctx.buf;
  Llvm_toplevel.emit_atom_show_table ~jit:true ctx;
  Buffer.add_buffer out ctx.Llvm_ctx.extra_fns;
  Llvm_ctor_desc.flush ctx out;
  Buffer.contents out

(* Emit a REPL let-binding as a .ll fragment.
   Creates a global [@repl_<name>] and an init function [@repl_<n>_init]
   that computes the value and stores it in the global. *)
(** Emit a REPL let-binding as a .ll fragment.
    Creates an init function [@repl_<n>_init] that computes the value and
    stores it in slot [dest_slot] via @march_repl_set.  No LLVM global is
    needed — the slot table in march_extras.c persists across .so reloads. *)
let emit_repl_decl ~emit_expr ?(fast_math=false) ~(n : int) ~(name : string)
    ~(val_ty : Tir.ty)
    ~(dest_slot : int)
    ~(prev_slots : repl_slot_info list)
    ~(fns : Tir.fn_def list)
    ?(extern_fns : Tir.fn_def list = [])
    ?(borrow_slots = false)
    ?(register_drops = false)
    ?(session_wraps : Llvm_ctx.session_wraps option)
    ~(types : Tir.type_def list)
    (body : Tir.expr) : string =
  ignore name;
  let ctx = Llvm_ctx.make_ctx ~fast_math ~repl:true ~type_defs:types () in
  ctx.Llvm_ctx.session_wraps <- session_wraps;
  let pseudo_mod : Tir.tir_module = { tm_name = "repl"; tm_types = types; tm_fns = fns; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  Llvm_toplevel.build_ctor_info ctx pseudo_mod;
  List.iter (fun fn ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) fn.Tir.fn_params);
      if fn.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true) fns;
  List.iter (fun fn ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) fn.Tir.fn_params);
      if fn.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true) extern_fns;
  List.iter (Llvm_toplevel.emit_fn ~emit_expr ctx) fns;
  let llty = Llvm_ctx.llvm_ty ctx val_ty in
  let init_name = Printf.sprintf "repl_%d_init" n in
  Printf.bprintf ctx.Llvm_ctx.buf "\ndefine void @%s() {\nentry:\n" init_name;
  let registration =
    emit_drop_registration ctx ~register_drops ~pseudo_mod
      { Tir.fn_name = init_name; fn_params = []; fn_ret_ty = val_ty;
        fn_body = body; fn_kind = Tir.FnNormal } in
  emit_prev_slot_bridges ~borrow:borrow_slots ctx prev_slots;
  let (actual_ty, result) = emit_expr ctx body in
  let result' = Llvm_ctx.coerce ctx actual_ty result llty in
  emit_store_to_slot ~prev_slots ctx dest_slot result' val_ty;
  Printf.bprintf ctx.Llvm_ctx.buf "  ret void\n}\n";
  let out = Buffer.create 4096 in
  Llvm_toplevel.emit_preamble ~repl:true out;
  Buffer.add_string out registration;
  List.iter (fun fn -> Buffer.add_string out (Llvm_toplevel.fn_declare_str fn ^ "\n")) extern_fns;
  Buffer.add_buffer out ctx.Llvm_ctx.preamble;
  Buffer.add_buffer out ctx.Llvm_ctx.buf;
  Llvm_toplevel.emit_atom_show_table ~jit:true ctx;
  Buffer.add_buffer out ctx.Llvm_ctx.extra_fns;
  Llvm_ctor_desc.flush ctx out;
  Buffer.contents out

(** Emit a REPL function declaration as a .ll fragment.
    The function is emitted at top level (callable by later fragments).
    A no-op [@repl_<n>_init] is emitted so the REPL runner can call it uniformly. *)
let emit_repl_fn ~emit_expr ?(fast_math=false) ~(n : int)
    ~(prev_slots : repl_slot_info list)
    ?(extern_fns : Tir.fn_def list = [])
    ~(types : Tir.type_def list)
    (fn : Tir.fn_def) : string =
  let ctx = Llvm_ctx.make_ctx ~fast_math ~repl:true ~type_defs:types () in
  let pseudo_mod : Tir.tir_module = { tm_name = "repl"; tm_types = types; tm_fns = [fn]; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  Llvm_toplevel.build_ctor_info ctx pseudo_mod;
  Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
  Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
  Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
  Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
    (List.map (fun (p : Tir.var) -> p.Tir.v_ty) fn.Tir.fn_params);
  if fn.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true;
  List.iter (fun f ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns f.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty f.Tir.fn_name f.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams f.Tir.fn_name (List.length f.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys f.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) f.Tir.fn_params);
      if f.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns f.Tir.fn_name true) extern_fns;
  emit_slot_loader_fns ctx prev_slots;
  Llvm_toplevel.emit_fn ~emit_expr ctx fn;
  let init_name = Printf.sprintf "repl_%d_init" n in
  Printf.bprintf ctx.Llvm_ctx.buf "\ndefine void @%s() {\nentry:\n  ret void\n}\n" init_name;
  let out = Buffer.create 4096 in
  Llvm_toplevel.emit_preamble ~repl:true out;
  List.iter (fun f -> Buffer.add_string out (Llvm_toplevel.fn_declare_str f ^ "\n")) extern_fns;
  Buffer.add_buffer out ctx.Llvm_ctx.preamble;
  Buffer.add_buffer out ctx.Llvm_ctx.buf;
  Llvm_toplevel.emit_atom_show_table ~jit:true ctx;
  Buffer.add_buffer out ctx.Llvm_ctx.extra_fns;
  Llvm_ctor_desc.flush ctx out;
  Buffer.contents out

(** Emit a REPL function declaration as a .ll fragment, and also store a
    first-class closure value in slot [dest_slot] via @march_repl_set.
    The init function [@repl_<n>_init] allocates the closure and writes it
    to the slot so later fragments can load it via @march_repl_get.

    [helper_fns] are DEFINED in this same fragment (not merely declared):
    the defun'd lambda helpers of a REPL `fn` must live in the same module
    as the fn itself, because a lambda body may reference the fn being
    defined (self-recursion through a lambda, `fn g(n) do ... fn y -> g(..)
    ... end`).  Compiling helpers in a separate fragment loaded FIRST left
    that reference dangling — macOS dlopen binds eagerly and fails with
    "symbol not found in flat namespace '_g'" even though the symbol's
    defining fragment was about to be loaded next. *)
let emit_repl_fn_with_closure_slot ~emit_expr ?(fast_math=false) ~(n : int)
    ~(bind_name : string)
    ~(dest_slot : int)
    ~(prev_slots : repl_slot_info list)
    ?(helper_fns : Tir.fn_def list = [])
    ?(extern_fns : Tir.fn_def list = [])
    ?(session_wraps : Llvm_ctx.session_wraps option)
    ~(types : Tir.type_def list)
    (fn : Tir.fn_def) : string =
  ignore bind_name;
  let ctx = Llvm_ctx.make_ctx ~fast_math ~repl:true ~type_defs:types () in
  ctx.Llvm_ctx.session_wraps <- session_wraps;
  let pseudo_mod : Tir.tir_module = { tm_name = "repl"; tm_types = types; tm_fns = fn :: helper_fns; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  Llvm_toplevel.build_ctor_info ctx pseudo_mod;
  List.iter (fun f ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns f.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty f.Tir.fn_name f.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams f.Tir.fn_name (List.length f.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys f.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) f.Tir.fn_params);
      if f.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns f.Tir.fn_name true)
    ((fn :: helper_fns) @ extern_fns);
  emit_slot_loader_fns ctx prev_slots;
  Llvm_toplevel.emit_fn ~emit_expr ctx fn;
  List.iter (Llvm_toplevel.emit_fn ~emit_expr ctx) helper_fns;
  (* Build a thin closure wrapper: @<fn>$clo_wrap(ptr %_clo, <concrete args>)
     via the canonical [clo_wrap_define] (see its doc comment) so this
     wrapper honors the SAME generic ptr ABI as every other closure-dispatch
     wrapper in this file: scalars tagged `(n<<1)|1`, doubles bitcast into
     the ptr slot, heap ptrs passed through.  ECallPtr call sites always
     read the result as `ptr` (see is_apply_fn) regardless of the callee's
     concrete return type — a wrapper that instead returned the raw
     concrete type (as this one used to) would declare a mismatched LLVM
     signature against that `call ptr` site, and the caller's conditional
     untag would reinterpret raw bits as tagged, corrupting odd Int
     results (B11). *)
  let fn_llvm_name = Llvm_ctx.llvm_name (Llvm_builtins.mangle_extern fn.Tir.fn_name) in
  let wrap_name = fn_llvm_name ^ "$clo_wrap" in
  let target_ret = Llvm_ctx.llvm_ret_ty ctx fn.Tir.fn_ret_ty in
  let param_tys = List.map (fun v -> Llvm_ctx.llvm_ty ctx v.Tir.v_ty) fn.Tir.fn_params in
  (* Same check-then-add emitted_wraps guard as the other two clo_wrap_define
     call sites: the fn is registered in ctx.top_fns BEFORE emit_fn above, so
     a body that references ITSELF as a first-class value (e.g.
     `let g = selfref`) already emitted this exact wrapper via emit_atom's
     top-fns wrap path — an unconditional second emission would define the
     same symbol twice in one fragment and clang rejects the module. *)
  (match Llvm_ctx.wrap_emit_kind ctx wrap_name with
   | `Skip -> ()
   | `Declare ->
     Buffer.add_string ctx.Llvm_ctx.extra_fns
       (Llvm_calls.clo_wrap_declare wrap_name param_tys)
   | `Define ->
     Buffer.add_string ctx.Llvm_ctx.extra_fns
       (Llvm_calls.clo_wrap_define ~drop_clo:ctx.Llvm_ctx.repl
          ~borrowed:(Option.value ~default:[]
                       (Clo_flags.borrowed_params fn.Tir.fn_name))
          ~deep_drops:(List.map
                         (fun v -> Llvm_calls.deep_drop_name
                             ~has_fn:(Hashtbl.mem ctx.Llvm_ctx.top_fns) v.Tir.v_ty)
                         fn.Tir.fn_params)
          wrap_name param_tys target_ret fn_llvm_name));
  (* Init function: allocate closure {header(16), fn_ptr} and store in the slot *)
  let init_name = Printf.sprintf "repl_%d_init" n in
  Printf.bprintf ctx.Llvm_ctx.buf "\ndefine void @%s() {\nentry:\n" init_name;
  Printf.bprintf ctx.Llvm_ctx.buf "  %%hp = call ptr @march_alloc(i64 24)\n";
  Printf.bprintf ctx.Llvm_ctx.buf "  %%tgp = getelementptr i8, ptr %%hp, i64 8\n";
  Printf.bprintf ctx.Llvm_ctx.buf "  store i32 0, ptr %%tgp, align 4\n";
  Printf.bprintf ctx.Llvm_ctx.buf "  %%fp = getelementptr i8, ptr %%hp, i64 16\n";
  Printf.bprintf ctx.Llvm_ctx.buf "  store ptr @%s, ptr %%fp, align 8\n" wrap_name;
  Printf.bprintf ctx.Llvm_ctx.buf "  %%cp = ptrtoint ptr %%hp to i64\n";
  Printf.bprintf ctx.Llvm_ctx.buf "  call void @march_repl_set(i64 %d, i64 %%cp)\n" dest_slot;
  Printf.bprintf ctx.Llvm_ctx.buf "  ret void\n}\n";
  let out = Buffer.create 4096 in
  Llvm_toplevel.emit_preamble ~repl:true out;
  List.iter (fun f -> Buffer.add_string out (Llvm_toplevel.fn_declare_str f ^ "\n")) extern_fns;
  Buffer.add_buffer out ctx.Llvm_ctx.preamble;
  Buffer.add_buffer out ctx.Llvm_ctx.buf;
  (* clo_wrap_define's output above lands in ctx.extra_fns (the same buffer
     every other closure-wrap call site appends to) — include it here or the
     wrapper text is silently dropped and @<fn>$clo_wrap becomes an undefined
     symbol at link/dlopen time (B11 sibling bug: this emitter used to omit
     extra_fns entirely). *)
  Llvm_toplevel.emit_atom_show_table ~jit:true ctx;
  Buffer.add_buffer out ctx.Llvm_ctx.extra_fns;
  Llvm_ctor_desc.flush ctx out;
  Buffer.contents out

(** Emit a collection of functions as a standalone LLVM IR module.
    Used for precompiling the stdlib to a cacheable .so fragment.
    No expression wrapper is emitted — just the function definitions. *)
let emit_fns_fragment
    ~emit_expr
    ~(types : Tir.type_def list)
    ~(fns : Tir.fn_def list)
    ?(extern_fns : Tir.fn_def list = [])
    ?(ffi_externs : Tir.extern_decl list = [])
    ?(session_wraps : Llvm_ctx.session_wraps option)
    ~(repl : bool)
    () : string =
  let ctx = Llvm_ctx.make_ctx ~repl ~type_defs:types () in
  ctx.Llvm_ctx.session_wraps <- session_wraps;
  let pseudo_mod : Tir.tir_module =
    { tm_name = "stdlib_prelude"; tm_types = types; tm_fns = fns; tm_externs = ffi_externs; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  Llvm_toplevel.build_ctor_info ctx pseudo_mod;
  (* A module's own `extern` C functions ([ffi_externs]: e.g. a library's
     BLAS binding, imported at the REPL) call straight into C, as they do in
     [Llvm_toplevel.emit_module]; without this each was an unknown callee. *)
  Llvm_toplevel.register_externs ctx ffi_externs;
  (* Register externals first so intra-fragment references resolve correctly. *)
  List.iter (fun f ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns f.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty f.Tir.fn_name f.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams f.Tir.fn_name (List.length f.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys f.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) f.Tir.fn_params);
      if f.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns f.Tir.fn_name true) extern_fns;
  List.iter (fun fn ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
        (List.map (fun (p : Tir.var) -> p.Tir.v_ty) fn.Tir.fn_params);
      if fn.Tir.fn_params = [] then Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true) fns;
  (* Mutual-TCO groups, exactly as [Llvm_toplevel.emit_module] handles them.
     A group of mutually TAIL-recursive functions is emitted as one combined
     dispatch function plus thin wrappers, which turns the cycle into a loop;
     its members must therefore NOT also be emitted individually by [emit_fn].

     Omitting this is a CORRECTNESS bug on the fragment path, not a lost
     optimization: without the combined function every mutual tail call
     becomes a real native call, so a source-level loop consumes one stack
     frame per iteration.  Fragments run on a green thread whose stack is
     capped at MARCH_STACK_MAX (1 MiB — runtime/march_scheduler.h), so a few
     thousand iterations walk off the reservation, miss
     [march_sigsegv_handler]'s growable-range check, and the process dies
     through that handler's `_exit(128 + sig)` — a bare exit 138/139 with no
     output and no usable backtrace.

     Measured on bench/interp/json_stream.march, whose `JsonStream.go` /
     `free_byte` / `str_byte` / `num_byte` / … cluster scans its input one
     byte per mutual tail call: under `--jit` it died once a single
     `JsonStream.feed` chunk exceeded roughly 6 KiB (~6.5k frames), while the
     same program at the same chunk size was green when compiled, because
     [emit_module] emitted the group.  Feeding the identical total input in
     4 KiB chunks also survived — the tell that the depth tracked frames per
     `feed` call rather than anything about the data. *)
  let mutual_groups = Llvm_tco.find_mutual_tco_groups ctx fns in
  let mutual_fn_names =
    List.concat_map (fun g -> List.map (fun fn -> fn.Tir.fn_name) g)
      mutual_groups in
  List.iter (Llvm_tco.emit_mutual_tco_group ~emit_expr ctx) mutual_groups;
  List.iter (fun fn ->
      if not (List.mem fn.Tir.fn_name mutual_fn_names) then
        Llvm_toplevel.emit_fn ~emit_expr ctx fn) fns;
  let out = Buffer.create 8192 in
  Llvm_toplevel.emit_preamble ~repl out;
  ignore (Llvm_toplevel.emit_extern_declares ctx out ffi_externs);
  List.iter (fun f -> Buffer.add_string out (Llvm_toplevel.fn_declare_str f ^ "\n")) extern_fns;
  Buffer.add_buffer out ctx.Llvm_ctx.preamble;
  Buffer.add_buffer out ctx.Llvm_ctx.buf;
  Llvm_toplevel.emit_atom_show_table ~jit:true ctx;
  Buffer.add_buffer out ctx.Llvm_ctx.extra_fns;
  Llvm_ctor_desc.flush ctx out;
  Buffer.contents out

(** Dead code, carried verbatim from [llvm_emit.ml] (Wave 3 Task 7 move):
    no caller exists anywhere in the tree (grepped at move time) — see
    specs/todos.md filing. *)
let llvm_ty_of_tir = Llvm_ctx.llvm_ty
