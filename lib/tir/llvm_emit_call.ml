(** Call codegen: the bodies of [Llvm_emit.emit_expr]'s general [EApp] arm
    and of its [ECallPtr] arms.

    Phase 2b of specs/plans/2026-08-19-compiler-file-decomposition.md, the
    per-arm delegation Phase 2 deferred.  Every arm keeps its exact position,
    guard and order in [emit_expr]'s match -- match order there is
    load-bearing (non-builtin arms interleave with builtin ones, and the TCO
    arms sit below several builtin arms), so nothing is grouped or reordered.
    Only the arm BODIES live here, byte-identical to the text they replaced.
    [emit_atom] is threaded in as a labelled callback, the convention
    [Llvm_emit_simd] and [Llvm_emit_nmap] established.

    Two [ECallPtr] arms are NOT here: the record-introspection redirect and
    the known-builtin redirect are each a single [emit_expr ctx (EApp ...)]
    line, shorter than the call that would replace them, and they are the only
    two arms in this territory that recurse.

    [fn_ret_tir] and [release_temp_boxes] moved with the bodies.
    [release_temp_boxes] had no other caller; [fn_ret_tir] still has three in
    [Llvm_emit.emit_atom], which now reaches for it here. *)

open Llvm_ctx

let llvm_ty = Llvm_ctx.llvm_ty
let llvm_ret_ty = Llvm_ctx.llvm_ret_ty
let is_apply_fn = Tir_names.is_apply_fn
let builtin_ret_ty = Builtin_table.ret_ty
let mangle_extern = Llvm_builtins.mangle_extern
let emit_raises_wrapper = Llvm_calls.emit_raises_wrapper
let fail_if_unresolved_iface_method = Llvm_calls.fail_if_unresolved_iface_method
let decode_simd_call = Llvm_emit_simd.decode_simd_call

(** Drop the temporary boxes a call site created for its native-vector args.
    Emitted straight after the call instruction (and, for a Float return,
    after the result register is captured), so there is no control flow
    between the call and the release and every path that reached the call
    reaches the release. *)
let release_temp_boxes (ctx : Llvm_ctx.ctx) (boxes : string list ref) : unit =
  List.iter
    (fun b -> Llvm_ctx.emit ctx (Printf.sprintf "call void @march_decrc(ptr %s)" b))
    !boxes;
  boxes := []

(** Return type of a function variable's type. *)
let fn_ret_tir (ty : Tir.ty) : Tir.ty =
  match ty with
  | Tir.TFn (_, ret) -> ret
  | other -> other

let emit_load_field = Llvm_data.emit_load_field

(** Unit as it crosses the uniform ptr closure ABI: 0, tagged.  A thunk type
    [() -> R] covers both [fn -> e], whose apply fn takes no argument, and
    [fn _ -> e], whose apply fn takes one.  A call [f()] writes none, so the
    second kind read whatever its argument register held and released it.  The
    call passes this word instead, as the C runtime does for the thunks it
    calls ([march_thunk_trampoline]).  Where the callee is known, [Known_call]
    adds the argument ([Known_call.direct_app]). *)
let unit_arg = "ptr inttoptr (i64 1 to ptr)"

(** Body of the general [EApp] arm: the direct-call path for everything no
    earlier arm intercepted. *)
let emit_generic_app ~emit_atom ctx (f : Tir.var) (args : Tir.atom list)
  : string * string =
  if args = [] && Tir_names.is_auth_layer_fn f.Tir.v_name
     && Hashtbl.mem ctx.top_fns f.Tir.v_name then
    (* A framed fn's layer, built once ([Auth_rt], [Llvm_ctx.emit_auth_layer_once]). *)
    ("ptr", Llvm_ctx.emit_auth_layer_once ctx
              (Llvm_ctx.llvm_name (mangle_extern f.Tir.v_name)))
  else
    (* Emit each arg once, collecting both type and value strings. *)
    let arg_pairs = List.map (fun a -> emit_atom ctx a) args in
    let arg_strs  = List.map (fun (ty, v) -> ty ^ " " ^ v) arg_pairs in
    (* Resolve unqualified cross-module references: lower.ml may emit a
       function reference without its module prefix (e.g. "base64_encode"
       for "Crypto.base64_encode").  Look up the qualified name first.
       Guard: if the bare name is already a direct top-level function, use
       it as-is — a same-module function shadows any cross-module match. *)
    let resolved_name =
      if Hashtbl.mem ctx.top_fns f.Tir.v_name then f.Tir.v_name
      else match Hashtbl.find_opt ctx.unqualified_fns f.Tir.v_name with
        | Some q -> q
        | None -> f.Tir.v_name
    in
    (* Guard against the coerce-catch-all class of bug: every simd_<t>_<op>
       builtin, including `load`/`store` (real lowerings now, not a
       deferred failwith — see the intercept arm's header comment above),
       must be caught by the [decode_simd_call] guard on the dedicated SIMD
       arm above and never reach this generic call path — reaching here for
       one means that arm's pattern/guard let it slip through, which would
       otherwise silently degrade to an unresolved
       `call ptr @simd_..._add(...)` auto-declared extern (or worse, corrupt
       via the ("ptr", scalar) coerce catch-all). Cheap insurance, unreachable
       by construction. *)
    if decode_simd_call resolved_name <> None then
      failwith ("simd builtin reached generic call path: " ^ resolved_name);
    (* ── Call-scoped SIMD vector temp boxes ────────────────────────────
       A vector argument whose ACTUAL emitted type is native (`<N x T>` — an
       ELet vector slot or a SIMD builtin result) is boxed here, by [coerce]'s
       (vec, "ptr") arm, into a fresh `march_simd_alloc` cell with rc=1.  That
       box is CALL-SCOPED: it never enters a TIR variable — it exists only
       between this argument coerce and the call — so Perceus accounting never
       sees it and no other party holds a reference to it.

       INVARIANT that makes releasing it after the call sound: the callee must
       provably not RETAIN the pointer.  That is true for, and ONLY for, a
       callee whose parameter got a native vector TCO slot
       ([Llvm_toplevel.emit_fn]'s `native_vec_slot` arm, tabulated in
       [ctx.native_vec_params] by a pre-pass): its entry prologue does one
       GEP + load of the payload and drops the pointer on the floor.  Releasing
       the box after the call therefore closes the per-call leak recorded in
       specs/progress/2026-08-11-simd-tco-entry-box-leak.md.

       It is NOT true in general.  A callee whose vector parameter stays `ptr`
       (any non-TCO fn, an apply fn, a mutual-TCO group member) is free to
       store that exact pointer into a heap aggregate which then owns it —
       `fn wrap(v) = [v]` compiles to `store ptr %v.arg, ptr %cons.field`.
       Releasing there frees a live list element: measured segfault, guarded by
       test/native/simd_vector_escape_arg.march.  Hence the table lookup rather
       than "release every box I created".

       Arguments that were ALREADY `ptr` before the coerce (a vector at rest in
       a variable/field) are never recorded: no box was created, [coerce] was
       the identity, and the box belongs to whoever owns the at-rest value.

       Scope note: this closes the leak for native-slot callees only.  Non-TCO
       vector params still leak one box per call on BOTH sides (neither caller
       nor callee releases) — that needs Perceus-level accounting, tracked in
       specs/todos/2026-08-12-simd-nontco-vector-param-leak.md. *)
    let native_vec_idxs =
      (* ARITY GUARD, not a formality: the indices are positional, so they only
         mean anything if this call site passes exactly the callee's declared
         parameter list.  The top_fn_param_tys coercion branch below already
         refuses to coerce on a length mismatch; the apply-fn (Boundary B)
         branch indexes positionally with no such check, so the guard lives
         here, where BOTH branches inherit it.  On any mismatch we record
         nothing and simply keep leaking — the safe direction. *)
      match Hashtbl.find_opt ctx.native_vec_params resolved_name with
      | Some idxs
        when Hashtbl.find_opt ctx.top_fn_nparams resolved_name
             = Some (List.length arg_pairs) -> idxs
      | Some _ | None -> []
    in
    (* The second party that provably does not retain the pointer: a callee
       whose parameter borrow inference classified BORROWED.  That is the same
       question the native-slot table answers for one shape, asked of every
       shape — a borrowed parameter is by definition never stored, returned or
       handed to an owning position, so `fn wrap(v) = [v]` (which IS owned)
       stays excluded and keeps its box, and the read-only callee that leaked
       one per call does not.  [Clo_flags] carries the modes Perceus converged
       on; a callee it did not register reads as "not borrowed", i.e. today's
       behaviour.  Same arity guard as above: the modes are positional. *)
    let borrowed_vec_param i =
      match Clo_flags.borrowed_params resolved_name with
      | Some modes when List.length modes = List.length arg_pairs ->
        (match List.nth_opt modes i with Some b -> b | None -> false)
      | Some _ | None -> false
    in
    let temp_boxes : string list ref = ref [] in
    let record_temp_box i ~from_ty ~to_ty boxed =
      if is_vec_ty from_ty && to_ty = "ptr"
         && (List.mem i native_vec_idxs || borrowed_vec_param i) then
        temp_boxes := boxed :: !temp_boxes
    in
    (* Boundary B: a direct call to an apply fn (known_call rewrote a
       non-escaping ECallPtr into EApp(apply_fn, ...)) must pass every scalar
       arg through the uniform ptr closure ABI — tag Int/Bool via (n<<1)|1,
       box Float via march_alloc_float, box a SIMD vector via march_simd_alloc
       — because the apply fn's params are now `ptr` (Task 4).  Ordinary
       top-level direct calls keep their concrete ABI, so guard the remap on
       is_apply_fn.

       The vector case (Task 4b) is the SAME defect the Float case documents,
       one representation later.  A locally-defined recursive `fn` threading a
       SIMD accumulator is reached by TWO call sites that must agree: this
       direct kickoff call (known_call rewrote the first, non-escaping
       ECallPtr into EApp(go$apply$N, ...)) and the closure's own indirect
       self-call through the fn-pointer field.  The indirect path derives its
       argument types from the callee's DECLARED params (all `ptr`) and so
       boxes correctly; this direct path derives them from each argument's
       ACTUAL emitted type, which for a vector-typed accumulator is the native
       `<4 x float>` register value (the register-residency form).  Without
       the remap the call read
         call ptr @go$apply$N(ptr %clo, ptr %i, <4 x float> %acc)
       against a definition taking `ptr %acc.arg`, so the callee dereferenced
       a register vector as a box pointer: SEGFAULT at every --opt level
       (specs/progress/2026-08-11-simd-nested-closure-vector-accumulator-
       segfault.md).  The uniform ptr ABI is not optional here — the same
       compiled body serves both call sites — so vectors box at this boundary
       exactly like Floats do.  Keeping a vector NATIVE across a call would
       require a whole cross-call vector ABI; the fast path for the shape that
       actually matters (a self-tail-recursive accumulator) is instead the
       native TCO slot in [Llvm_toplevel.emit_fn], which never crosses a real
       call at all. *)
    (* Float boxes created at THIS call site for a direct apply-fn call
       (Boundary B) are released right after the call — the Float sibling of
       the SIMD [record_temp_box] machinery above, with the same soundness
       key: the release happens only when the CALLEE DEFINITION's declared
       parameter is genuinely `double`, in which case its entry prologue
       (Llvm_toplevel.emit_fn's is_apply_wrapper arm) unboxes the incoming
       pointer once and never reads it again — the box has no owner but this
       call site.  A param that stayed generic (`ptr` — an erased/polymorphic
       apply fn) may RETAIN the argument, so its index is never listed and
       that box still leaks (the safe direction); same arity guard as
       [native_vec_idxs], since the indices are positional.  Measured before
       this release: one leaked march_float_box per Float param per call,
       unbounded (test/native/native_float_box_abi_leak_probe.march). *)
    let apply_float_param_idxs =
      if is_apply_fn resolved_name
         (* Direct devirtualized SELF-call (known_call rewrote the recursive
            back-edge): post-call instructions would defeat LLVM's tail-call
            elimination and stack-overflow deep recursion — same exemption,
            same rationale, as the ECallPtr arm's is_potential_self_call. *)
         && resolved_name <> ctx.cur_emit_fn
         && Hashtbl.find_opt ctx.top_fn_nparams resolved_name
            = Some (List.length arg_pairs)
      then
        match Hashtbl.find_opt ctx.top_fn_param_tys resolved_name with
        | Some param_tirs ->
          (* An ERASED param ([TVar]) qualifies too: its apply fn's prologue
             takes its own reference to an incoming Float box
             ([march_clo_param_own], Llvm_toplevel.emit_fn), so whatever the
             body does with the param spends that reference, not ours. *)
          List.mapi (fun i t ->
              (i, llvm_ty ctx t = "double"
                  || (match t with Tir.TVar _ -> true | _ -> false)))
            param_tirs
          |> List.filter (fun (_, is_dbl) -> is_dbl)
          |> List.map fst
        | None -> []
      else []
    in
    (* An ERASED argument (a [TVar] variable) handed to an apply fn may be a
       Float box at run time.  Perceus handed the callee a reference to it,
       but a closure callee never consumes a Float box ([Clo_flags]), so this
       call site releases that reference after the call.  The Float test is
       taken BEFORE the call: a non-Float argument is the callee's and may be
       gone by the time the call returns.  [march_clo_float_arg] returns the
       box, or null (a no-op release) for anything else. *)
    let erased_float_args : string list ref = ref [] in
    let note_erased_float_arg atom v =
      match atom with
      | Tir.AVar { Tir.v_ty = Tir.TVar _; _ } ->
        let fa = fresh ctx "cfa" in
        emit ctx (Printf.sprintf "%s = call ptr @march_clo_float_arg(ptr %s)" fa v);
        erased_float_args := fa :: !erased_float_args
      | _ -> ()
    in
    let float_temp_boxes : string list ref = ref [] in
    let release_float_temp_boxes () =
      List.iter
        (fun b ->
           emit ctx (Printf.sprintf "call void @march_decrc_local(ptr %s)" b))
        (!float_temp_boxes @ !erased_float_args);
      float_temp_boxes := [];
      erased_float_args := []
    in
    let arg_strs =
      if is_apply_fn resolved_name then
        List.mapi (fun i ((ty, v), atom) ->
          if ty = "i64" || ty = "double" || is_vec_ty ty then
            let v' = coerce ctx ty v "ptr" in
            record_temp_box i ~from_ty:ty ~to_ty:"ptr" v';
            if ty = "double" && List.mem i apply_float_param_idxs then
              float_temp_boxes := v' :: !float_temp_boxes;
            "ptr " ^ v'
          else begin
            if ty = "ptr" && resolved_name <> ctx.cur_emit_fn then
              note_erased_float_arg atom v;
            ty ^ " " ^ v
          end) (List.combine arg_pairs args)
      else
        (* Coerce each argument's ACTUAL emitted representation to the
           callee's declared parameter type when known and arity matches.
           A value whose static var type is a generic/polymorphic ADT field
           (always "ptr" — boxed for scalars — under the uniform-slot
           convention; see Llvm_case's ce_fields-driven field extraction)
           flowing directly into a monomorphic callee's native scalar
           parameter (e.g. Float → "double") otherwise passes through
           un-coerced, producing an LLVM call with mismatched argument
           types that reads garbage at the callee (the
           Array.from_list$..$Float compiled-wrong-value bug: pushing a
           list element extracted from a generic Cons field into a
           concrete Array.push$..$Float always read 0.0 for the element). *)
        match Hashtbl.find_opt ctx.top_fn_param_tys resolved_name with
        | Some param_tirs when List.length param_tirs = List.length arg_pairs ->
          List.mapi (fun i (param_tir, (ty, v)) ->
            let param_ty = llvm_ty ctx param_tir in
            let v' = coerce ctx ty v param_ty in
            record_temp_box i ~from_ty:ty ~to_ty:param_ty v';
            param_ty ^ " " ^ v'
          ) (List.combine param_tirs arg_pairs)
        | _ ->
          (* Compiler builtins (int_to_string, math_sqrt, ...) are never
             registered in top_fn_param_tys — that table only covers
             user-defined fns/externs.  Without this, a builtin whose C
             signature takes a native scalar (i64/double) called with an
             argument bound via the uniform ptr-slot convention (e.g. a
             tuple or ADT field, always "ptr", tagged/boxed) passes through
             un-coerced: the raw tagged bits (e.g. (3<<1)|1 = 7) land in the
             native param verbatim instead of being untagged, so
             `Some((top, _)) -> int_to_string(top)` printed "7" instead of
             "3" compiled-only (interpreter unaffected — no such repr
             split there). Reuse the builtin's own declare_sig (single
             source of truth, already used for the preamble) rather than a
             second hand-maintained param-type table that could drift.

             Only the "ptr" (generic/erased slot) -> "i64"/"double" (native
             scalar) direction is coerced — the one the bug above needs.
             The REVERSE direction ("i64"/"double" arg -> a declared "ptr"
             param) must NOT go through [coerce]: several builtins
             (csv_next_row/csv_close, file_close, ...) declare a "ptr" C
             parameter for an opaque native handle whose March-level type
             is plain Int, purely as a typechecking convention — the value
             already IS a raw pointer, not a generic scalar needing the
             boxed-slot tag.  [coerce]'s ("i64","ptr") case unconditionally
             applies (v<<1)|1 (the boxing convention for a genuine Int
             entering a generic slot), which corrupts such handles: passed
             to their own runtime accessor, the tagged/shifted bit pattern
             no longer resolves to the handle's real heap address (found
             via bisection to this commit — Csv.read_all read every row's
             fields off a bogus tagged "handle", nondeterministically
             misreading it as EOF or as a wild pointer, exit 138/139).
             LLVM's opaque-pointer calls don't require the call-site's
             argument types to match the callee's declared prototype
             (i64 and ptr share the same register/ABI class), so leaving
             the value's own type/representation untouched here reproduces
             the pre-regression, correct behavior exactly. *)
          (match Llvm_builtins.builtin_param_llvm_tys resolved_name with
           | Some param_llvm_tys when List.length param_llvm_tys = List.length arg_pairs ->
             List.mapi (fun i (param_ty, (ty, v)) ->
               if ty = "ptr" && (param_ty = "i64" || param_ty = "double") then
                 let v' = coerce ctx ty v param_ty in
                 param_ty ^ " " ^ v'
               (* Reverse direction — a raw scalar (i64/double) flowing into a
                  declared "ptr" param — is skipped in general (opaque handles),
                  but ENABLED for slots whose March type is a generic TVar: the
                  erased uniform slot needs the BOXED scalar (Int tagged, Float
                  boxed), else an inlined raw literal is stored at the wrong
                  representation. See builtin_boxed_generic_params_tbl. *)
               else if param_ty = "ptr" && (ty = "i64" || ty = "double")
                       && Llvm_builtins.builtin_param_is_boxed_generic resolved_name i then
                 let v' = coerce ctx ty v "ptr" in
                 "ptr " ^ v'
               else ty ^ " " ^ v
             ) (List.combine param_llvm_tys arg_pairs)
           | _ -> arg_strs)
    in
    if ctx.owned_closure <> None then begin
      let modes = Clo_flags.borrowed_params resolved_name in
      List.iteri (fun i (ty, value) ->
        let borrowed = match modes with
          | Some modes -> Option.value ~default:false (List.nth_opt modes i)
          | None -> Borrow.is_borrowed Borrow.empty resolved_name i
        in
        if ty = "ptr" && not borrowed then Llvm_ctx.disown_closure_value ctx value
      ) arg_pairs
    end;
    let args_str = String.concat ", " arg_strs in
    let fname    = match Hashtbl.find_opt ctx.extern_map resolved_name with
      | Some c_name -> c_name
      | None -> mangle_extern resolved_name in
    (* Determine return type: check known builtins first, then the registered
       fn_def return type (if any), then fall back to the call-site TFn annotation.
       The call-site type may be TVar "_" in JIT mode (empty type_map), so
       top_fn_ret_ty gives the concrete type from the function's definition. *)
    let ret_tir  = match builtin_ret_ty f.Tir.v_name with
      | Some t -> t
      | None   ->
        (match Hashtbl.find_opt ctx.top_fn_ret_ty resolved_name with
         (* The function IS registered but with an unresolved TVar return, so
            its definition emits `ret ptr` (the generic representation).  The
            call site MUST therefore read the result as ptr and let the
            consumer coerce/untag to its concrete type — using the call-site
            scalar type here would emit `call i64` against a `ret ptr` body,
            reinterpreting a tagged generic value as a raw scalar (e.g. a
            dynamic record-field read returning `(n<<1)|1` read back as `3`).
            Mirrors the zero-arg AVar path. *)
         | Some (Tir.TVar _) -> Tir.TVar "_"
         (* Unregistered (extern/interface dispatch): the call-site annotation
            is the only type info; the forward declaration uses it too. *)
         | None -> fn_ret_tir f.Tir.v_ty
         | Some t -> t)
    in
    (* Apply wrappers use the generic ptr ABI (see [is_apply_fn]); known_call
       rewrites ECallPtr→EApp(apply_fn, ...) for non-escaping closures, so this
       direct path must read the result as ptr too. *)
    let ret_ty =
      if is_apply_fn resolved_name then "ptr" else llvm_ret_ty ctx ret_tir in
    (* A callee that is not a module function, an extern, a runtime symbol or
       a [Builtin_table] builtin is a compile error ([Llvm_calls.Unknown_callee]),
       after the unresolved-interface-method guard has had its chance to give
       the more specific diagnostic.  This used to [declare] the name and leave
       the failure to the linker.  One exception keeps the declare: a JIT
       fragment calling a function an earlier fragment compiled. *)
    let is_known_fn =
      Llvm_calls.is_known_callee ctx ~v_name:f.Tir.v_name ~resolved_name ~fname
    in
    (* Unresolved bare interface-method guard — see
       [fail_if_unresolved_iface_method]; the ECallPtr no-var-slot catch-all
       applies the identical guard. *)
    if not is_known_fn then begin
      if Llvm_ctx.is_repl_prior_fn resolved_name then
        Llvm_calls.declare_prior_fragment_fn ctx ~fname ~ret_ty ~arg_pairs
      else begin
        fail_if_unresolved_iface_method ~args ctx f.Tir.v_name;
        Llvm_calls.unknown_callee ctx f.Tir.v_name
      end
    end;
    if Hashtbl.mem ctx.raises_externs resolved_name then
      emit_raises_wrapper ctx ~fname ~ret_tir ~arg_pairs
    else if Hashtbl.mem ctx.blocking_externs resolved_name then
      Llvm_calls.emit_blocking_call ~int_ret:(ret_tir = Tir.TInt) ctx ~fname ~ret_ty ~arg_pairs ~resolved_name
    else if (match ctx.hr_config with
             | None -> false
             | Some cfg ->
               (* Boundary→boundary call: route through the versioned dispatch
                  table so the callee can be hot-swapped at runtime. *)
               Hashtbl.mem ctx.top_fns resolved_name
               && (Hot_reload.needs_dispatch cfg ~caller_module:ctx.hr_cur_module
                     ~callee_module:(module_of_name resolved_name)
                   (* an entry-file top-level fn: bare-named, so its module
                      says nothing (Hot_reload.is_entry_file_slot) *)
                   || Hot_reload.is_entry_file_slot cfg resolved_name
                   || Hot_reload.is_work_entry resolved_name)
               (* A self-call stays direct: a running invocation finishes on
                  the version it started on, as a self-TAIL-call (a loop,
                  never a call) always did.  Dispatching it cost ~5 ns per
                  call: a recursive `fib` in the entry module, a slot since
                  2026-10-01, ran 4.8x slower under --hot-reload
                  (specs/progress/2026-10-01-hcr-topology-app-functions-no-dispatch-slots.md).
                  Mutual recursion through two slots still dispatches. *)
               && not (String.equal resolved_name ctx.hr_cur_fn)
               (* The live-data migration check (M10) runs BEFORE its build
                  is activated: a dispatched call would reach the running
                  version's migrate_state and predicates, so its own calls
                  stay inside its image.  What those call still dispatches
                  (residual, specs/progress/2026-11-05-hcr-live-data-migration-check.md). *)
               && not (Tir_names.is_migrate_check_name ctx.hr_cur_fn)
               && Hot_reload.Name_table.id_of ctx.hr_names resolved_name <> None)
    then begin
      (* 1-based; 0 = sentinel.  A patch .so resolves it by name at load
         (Llvm_ctx.hr_slot_id). *)
      let name_id =
        match Hot_reload.Name_table.id_of ctx.hr_names resolved_name with
        | Some i -> Llvm_ctx.hr_slot_id ctx resolved_name i | None -> "0" in
      let vslot = fresh ctx "hrver" in
      emit ctx (Printf.sprintf "%s = alloca i32" vslot);
      let fp = fresh ctx "hrfp" in
      (* The proc-owned frame stack preserves the caller's routing epoch.
         enter_unit pins both that epoch and the selected version; leave
         restores the enclosing context, and runtime catchers unwind both
         on panic/cancellation. Entry frames (including main) are pinned
         before user code runs, so the first call after a deploy is safe. *)
      let work_entry = Hot_reload.is_work_entry resolved_name in
      if work_entry then begin
        let expected = match Hashtbl.find_opt ctx.hr_sig_hashes resolved_name with
          | Some h when h <> "" -> Llvm_ctx.intern_string ctx h
          | _ -> failwith ("missing work-entry ABI: " ^ resolved_name) in
        emit ctx (Printf.sprintf
          "%s = call ptr @march_dispatch_enter_work_compatible(i32 %s, ptr %s, ptr %s)"
          fp name_id expected vslot)
      end else
        emit ctx (Printf.sprintf
          "%s = call ptr @march_dispatch_enter_unit(i32 %s, ptr %s)" fp name_id vslot);
      (* Startup-warmup guard.  march_dispatch_enter returns NULL when the target
         slot has not been published yet (or the publish is not yet visible to
         this thread) — e.g. an HTTP worker thread serving a request during the
         first few seconds while the dispatch table is still being filled in.
         In that window fall back to a DIRECT static call to the baseline symbol
         (the exact fn we would have published), rather than jumping through a
         NULL fn_ptr.  No leave is issued on this path: enter did not pin a
         version when it returned NULL. *)
      let is_null = fresh ctx "hrnull" in
      emit ctx (Printf.sprintf "%s = icmp eq ptr %s, null" is_null fp);
      let blk_direct = fresh_block ctx "hr_direct" in
      let blk_disp   = fresh_block ctx "hr_disp" in
      let blk_cont   = fresh_block ctx "hr_cont" in
      emit ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s"
                  is_null blk_direct blk_disp);
      (* Direct (baseline) path — table not ready. *)
      emit_label ctx blk_direct;
      let direct_r =
        if work_entry then begin
          let message = "hot reload: incompatible generated work entry " ^ resolved_name ^ "; restart required" in
          let bytes = Llvm_ctx.intern_string ctx message in
          let value = fresh ctx "hr_error" in
          emit ctx (Printf.sprintf "%s = call ptr @march_string_lit(ptr %s, i64 %d)"
            value bytes (String.length message));
          emit ctx (Printf.sprintf "call void @march_panic(ptr %s)" value);
          emit ctx "unreachable";
          None
        end else if ret_ty = "void" then begin
          emit ctx (Printf.sprintf "call void @%s(%s)" fname args_str);
          None
        end else begin
          let r = fresh ctx "crd" in
          emit ctx (Printf.sprintf "%s = call %s @%s(%s)"
                      r ret_ty fname args_str);
          Some r
        end
      in
      let blk_direct = ctx.cur_block in
      if not work_entry then emit ctx (Printf.sprintf "br label %%%s" blk_cont);
      (* Dispatched path — pinned to a published version; must leave after. *)
      emit_label ctx blk_disp;
      let disp_r =
        if ret_ty = "void" then begin
          emit ctx (Printf.sprintf "call void %s(%s)" fp args_str);
          None
        end else begin
          let r = fresh ctx "cr" in
          emit ctx (Printf.sprintf "%s = call %s %s(%s)" r ret_ty fp args_str);
          Some r
        end
      in
      let blk_disp = ctx.cur_block in
      let v = fresh ctx "hrv" in
      emit ctx (Printf.sprintf "%s = load i32, ptr %s" v vslot);
      emit ctx (Printf.sprintf
        "call void @march_dispatch_leave_unit(i32 %s, i32 %s)" name_id v);
      emit ctx (Printf.sprintf "br label %%%s" blk_cont);
      (* Continuation — merge the two call results. *)
      emit_label ctx blk_cont;
      let result =
        match direct_r, disp_r with
        | Some rd, Some rs ->
          let phi = fresh ctx "hrphi" in
          emit ctx (Printf.sprintf "%s = phi %s [ %s, %%%s ], [ %s, %%%s ]"
                      phi ret_ty rd blk_direct rs blk_disp);
          (ret_ty, phi)
        | None, Some rs when work_entry -> (ret_ty, rs)
        | _ -> ("i64", "0")
      in
      result
    end
    else if ret_ty = "void" then begin
      emit ctx (Printf.sprintf "call void @%s(%s)" fname args_str);
      release_temp_boxes ctx temp_boxes;
      release_float_temp_boxes ();
      ("i64", "0")
    end else begin
      let r = fresh ctx "cr" in
      emit ctx (Printf.sprintf "%s = call %s @%s(%s)" r ret_ty fname args_str);
      release_temp_boxes ctx temp_boxes;
      release_float_temp_boxes ();
      (* A Float-returning apply fn ALWAYS hands back a freshly-allocated
         march_float_box: its `double` result has no other route into the
         erased ptr slot than the return-path coerce / clo_wrap's
         double-return arm, and that box goes straight to `ret` without being
         stored anywhere.  This call site is therefore its sole owner: unbox
         here and release the box, yielding the raw double (a consumer that
         needs the erased form re-boxes fresh via coerce — Float is
         immutable, so the copy is unobservable).  Before this release the
         box leaked, one per call, unbounded — the return half of
         test/native/native_float_box_abi_leak_probe.march.  The hot-reload
         dispatch branch above deliberately skips this (and the temp-box
         releases): dispatched apply-fn calls keep the old leak rather than
         risk releasing across a version boundary — the safe direction. *)
      (* A builtin on [Llvm_builtins.builtin_owned_boxed_return] has the same
         shape one representation removed: it DECLARES `ptr` (its March return
         is a generic 'a) but at this call site the concrete type is Float, so
         the value coming back is a march_float_box the runtime allocated and
         nothing else holds.  Without the release the box leaked once per call
         — half of NativeArray.fold_float's measured 2-per-call, the other half
         being the initial accumulator box now released in the runtime's
         fold_release_prev_acc.  The list is an allowlist because the shape
         alone does not imply ownership: typed_array_get returns an element the
         array still owns, and releasing THAT here would be a use-after-free. *)
      (* [ret_tir] for an allowlisted builtin is its DECLARED return, which is
         the generic ['a] the table exists to describe — never "double". The
         concrete type for THIS call is the call-site TFn annotation, so read
         the Float-ness from there; when that annotation is itself unresolved
         (TVar "_" in JIT mode) the test fails and the box keeps its old leak,
         which is the safe direction. *)
      let owned_boxed_scalar_return =
        Llvm_builtins.builtin_owned_boxed_return resolved_name
        && ret_ty = "ptr"
        && llvm_ret_ty ctx (fn_ret_tir f.Tir.v_ty) = "double"
      in
      (* An apply fn whose return stayed erased ([TVar]) hands back an owned
         reference too, and at a Float call site that reference is a box only
         this call site holds (a flow-through of a Float argument is the
         callee's own reference: [march_clo_param_own]). *)
      let erased_float_return =
        is_apply_fn resolved_name
        && (match ret_tir with Tir.TVar _ -> true | _ -> false)
        && llvm_ret_ty ctx (fn_ret_tir f.Tir.v_ty) = "double"
      in
      if ((is_apply_fn resolved_name && llvm_ret_ty ctx ret_tir = "double")
          || owned_boxed_scalar_return || erased_float_return)
         && resolved_name <> ctx.cur_emit_fn (* self-tail-call exemption *)
      then begin
        let d = fresh ctx "crf" in
        emit ctx (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" d r);
        emit ctx (Printf.sprintf "call void @march_decrc_local(ptr %s)" r);
        ("double", d)
      end else
        (ret_ty, r)
    end

(** Body of the [ECallPtr]-to-a-`raises`-extern arm. *)
let emit_callptr_raises ~emit_atom ctx (f : Tir.var) (args : Tir.atom list)
  : string * string =
    let arg_pairs = List.map (fun a -> emit_atom ctx a) args in
    let rn =
      if Hashtbl.mem ctx.top_fns f.Tir.v_name then f.Tir.v_name
      else match Hashtbl.find_opt ctx.unqualified_fns f.Tir.v_name with
        | Some q -> q | None -> f.Tir.v_name in
    let fname = match Hashtbl.find_opt ctx.extern_map rn with
      | Some c_name -> c_name | None -> mangle_extern rn in
    let ret_tir = match Hashtbl.find_opt ctx.top_fn_ret_ty rn with
      | Some t -> t | None -> fn_ret_tir f.Tir.v_ty in
    emit_raises_wrapper ctx ~fname ~ret_tir ~arg_pairs

(** Body of the [ECallPtr]-to-a-`blocking`-extern arm. *)
let emit_callptr_blocking ~emit_atom ctx (f : Tir.var) (args : Tir.atom list)
  : string * string =
    let arg_pairs = List.map (fun a -> emit_atom ctx a) args in
    let rn =
      if Hashtbl.mem ctx.top_fns f.Tir.v_name then f.Tir.v_name
      else match Hashtbl.find_opt ctx.unqualified_fns f.Tir.v_name with
        | Some q -> q | None -> f.Tir.v_name in
    let fname = match Hashtbl.find_opt ctx.extern_map rn with
      | Some c_name -> c_name | None -> mangle_extern rn in
    let ret_tir = match Hashtbl.find_opt ctx.top_fn_ret_ty rn with
      | Some t -> t | None -> fn_ret_tir f.Tir.v_ty in
    let ret_ty = llvm_ret_ty ctx ret_tir in
    Llvm_calls.emit_blocking_call ~int_ret:(ret_tir = Tir.TInt) ctx ~fname ~ret_ty ~arg_pairs
      ~resolved_name:rn

(** Body of the [ECallPtr]-to-an-unqualified-cross-module-function arm. *)
let emit_callptr_unqualified ~emit_atom ctx (f : Tir.var)
  (args : Tir.atom list) : string * string =
    let qualified = Hashtbl.find ctx.unqualified_fns f.Tir.v_name in
    let arg_strs = List.map (fun a ->
        let (ty, v) = emit_atom ctx a in ty ^ " " ^ v
      ) args in
    let args_str = String.concat ", " arg_strs in
    let fname = match Hashtbl.find_opt ctx.extern_map qualified with
      | Some c_name -> c_name
      | None -> mangle_extern qualified in
    let ret_tir = match Hashtbl.find_opt ctx.top_fn_ret_ty qualified with
      (* TVar-registered fn emits `ret ptr`; call as ptr, consumer coerces. *)
      | Some (Tir.TVar _) -> Tir.TVar "_"
      | None -> fn_ret_tir f.Tir.v_ty
      | Some t -> t
    in
    let ret_ty = llvm_ret_ty ctx ret_tir in
    if ret_ty = "void" then begin
      emit ctx (Printf.sprintf "call void @%s(%s)" fname args_str);
      ("i64", "0")
    end else begin
      let r = fresh ctx "cr" in
      emit ctx (Printf.sprintf "%s = call %s @%s(%s)" r ret_ty fname args_str);
      (ret_ty, r)
    end

(** Body of the [ECallPtr]-with-no-local-alloca-slot arm: a direct call to
    the global function. *)
let emit_callptr_global ~emit_atom ctx (f : Tir.var) (args : Tir.atom list)
  : string * string =
    let arg_pairs = List.map (fun a -> emit_atom ctx a) args in
    let arg_strs  = List.map (fun (ty, v) -> ty ^ " " ^ v) arg_pairs in
    let args_str  = String.concat ", " arg_strs in
    let resolved_name = match Hashtbl.find_opt ctx.unqualified_fns f.Tir.v_name with
      | Some q -> q
      | None -> f.Tir.v_name
    in
    let fname = match Hashtbl.find_opt ctx.extern_map resolved_name with
      | Some c_name -> c_name
      | None -> mangle_extern resolved_name in
    let ret_tir =
      match builtin_ret_ty f.Tir.v_name with
      | Some t -> t
      | None ->
        (match Hashtbl.find_opt ctx.top_fn_ret_ty resolved_name with
         (* TVar-registered fn emits `ret ptr`; call as ptr, consumer coerces. *)
         | Some (Tir.TVar _) -> Tir.TVar "_"
         | None -> fn_ret_tir f.Tir.v_ty
         | Some t -> t)
    in
    let ret_ty = llvm_ret_ty ctx ret_tir in
    (* A callee that is not a module function, an extern, a runtime symbol or
       a [Builtin_table] builtin is a compile error ([Llvm_calls.Unknown_callee]),
       after the unresolved-interface-method guard has had its chance to give
       the more specific diagnostic.  This used to [declare] the name and leave
       the failure to the linker.  One exception keeps the declare: a JIT
       fragment calling a function an earlier fragment compiled. *)
    let is_known_fn =
      Llvm_calls.is_known_callee ctx ~v_name:f.Tir.v_name ~resolved_name ~fname
    in
    (* Unresolved bare interface-method guard — see
       [fail_if_unresolved_iface_method]; the EApp general-call path applies
       the identical guard. *)
    if not is_known_fn then begin
      if Llvm_ctx.is_repl_prior_fn resolved_name then
        Llvm_calls.declare_prior_fragment_fn ctx ~fname ~ret_ty ~arg_pairs
      else begin
        fail_if_unresolved_iface_method ~args ctx f.Tir.v_name;
        Llvm_calls.unknown_callee ctx f.Tir.v_name
      end
    end;
    if ret_ty = "void" then begin
      emit ctx (Printf.sprintf "call void @%s(%s)" fname args_str);
      ("i64", "0")
    end else begin
      let r = fresh ctx "cr" in
      emit ctx (Printf.sprintf "%s = call %s @%s(%s)" r ret_ty fname args_str);
      (ret_ty, r)
    end

(** Body of the generic [ECallPtr] arm: an indirect call dispatched through
    a closure struct. *)
let emit_callptr_closure ~emit_atom ctx (fn_atom : Tir.atom)
  (args : Tir.atom list) : string * string =
    (* The callee may surface as i64 when its TIR type is an unconstrained
       TVar (e.g. a closure captured through an erased env slot or passed to
       an erased i64 param).  Under the conditional-untag convention
       (coerce ptr→i64 ashr's ONLY odd/tagged values), a heap pointer
       flowing through a scalar-typed view is preserved verbatim — the i64
       holds the full even pointer.  Restore it with a bare inttoptr.
       NEVER use coerce i64→ptr here: its (n<<1)|1 immediate tagging would
       corrupt the pointer and the fn-ptr load below would jump to garbage. *)
    let (clo_ty, clo_val) = emit_atom ctx fn_atom in
    let clo_ptr =
      if clo_ty = "ptr" then clo_val
      else begin
        let v64 = if clo_ty = "i64" then clo_val
                  else coerce ctx clo_ty clo_val "i64" in
        let r = fresh ctx "cv" in
        emit ctx (Printf.sprintf "%s = inttoptr i64 %s to ptr" r v64);
        r
      end
    in
    let fn_ptr = emit_load_field ctx clo_ptr 0 "ptr" in
    let nargs = List.length args in
    let ret_tir = match fn_atom with
      | Tir.AVar v ->
        (match v.Tir.v_ty with
         | Tir.TFn (ps, ret) when List.length ps = nargs -> ret
         (* Partial application: FEWER arguments than parameters.  The
            typechecker's curried `b -> a -> b` reaches here flattened to
            TFn([b; a], b) ([Lower_types.convert_ty]) when the callee's type
            comes from inference (e.g. a callback captured by a local fn, as in
            Enum.fold), so `f(acc)` is a closure of the remaining parameters.
            Without this arm the result fell through to [ctx.ret_ty] below:
            inside a Float-returning fn the closure was unboxed as a Float and
            released (specs/progress/2026-12-17-partial-application-float-result-corrupts-closure.md). *)
         | Tir.TFn (ps, ret) when nargs >= 1 && nargs < List.length ps ->
           Tir.TFn (List.filteri (fun i _ -> i >= nargs) ps, ret)
         (* A zero-argument call of a `() -> R` value: the typechecker's
            arrow for `fn -> e` converts to TFn([TTuple []], R) (or a TUnit
            parameter), but the lambda's
            apply fn takes no argument and the call passes none.  Seen where a
            binding's type comes from the typechecker rather than the lambda
            (a REPL `let f = fn -> 1` read back from its slot); without this
            arm the return fell through to [ctx.ret_ty] below and a REPL
            fragment's `()` made `f()` a void call returning 0
            (specs/progress/2026-11-11-repl-zero-arg-closure-returns-zero.md). *)
         | Tir.TFn ([ (Tir.TUnit | Tir.TTuple []) ], ret) when nargs = 0 -> ret
         | Tir.TFn _ as ty ->
           (* Uncurry the TFn chain: TFn([a], TFn([b], R)) with 2 args → R.
              Defun flattens curried apply functions but keeps the original
              curried type on the variable, so nargs > List.length ps.
              Walk the chain consuming one param per arg until we've matched
              all args or run out of TFn wrappers. *)
           let rec uncurry_ret n t =
             if n = 0 then t
             else match t with
               | Tir.TFn ([_], ret) -> uncurry_ret (n - 1) ret
               | Tir.TFn (ps, ret) when n >= List.length ps ->
                 uncurry_ret (n - List.length ps) ret
               (* The count ends inside a multi-parameter link (a mixed
                  chain such as TFn([a], TFn([b; c], R)) called with 2):
                  the result is a closure of that link's remaining
                  parameters, as in the flat partial-application arm above.
                  Without this arm the fallback below took ctx.ret_ty. *)
               | Tir.TFn (ps, ret) ->
                 Tir.TFn (List.filteri (fun i _ -> i >= n) ps, ret)
               | _ -> Tir.TVar "_"
           in
           (match ty with
            | Tir.TFn (ps, ret) -> uncurry_ret (nargs - List.length ps) ret
            | _ -> Tir.TVar "_")
         | other -> other)
      | _ -> Tir.TVar "_"
    in
    (* Self-recursive closure calls surface as TFn(known_params) -> '_: the
       return type was left as an unresolved tyvar during recursive inference
       in lowering, even though the lifted apply fn has a concrete return type
       (e.g. a local [fn go(mi, acc) -> Int] whose body self-calls [go]).  With
       an erased return we'd emit `call ptr` and read the apply fn's raw scalar
       i64 return as a tagged pointer; the enclosing case-merge / return
       coercion then conditional-untags it (ashr on odd values), corrupting odd
       Int results.  A self-recursive call returns the enclosing function's own
       return type, so fall back to ctx.ret_ty when it is concrete.  Guarded to
       the TFn-with-known-params shape so fully-erased closure values (genuine
       TVar callees that may return heap pointers) keep the ptr ABI. *)
    let callee_is_tfn = match fn_atom with
      | Tir.AVar v -> (match v.Tir.v_ty with Tir.TFn _ -> true | _ -> false)
      | _ -> false
    in
    let ret_tir =
      match ret_tir with
      | Tir.TVar _ when callee_is_tfn ->
        (match ctx.ret_ty with Tir.TVar _ -> ret_tir | concrete -> concrete)
      | _ -> ret_tir
    in
    (* This is the indirect closure-struct dispatch: the fn-pointer always
       targets a closure apply wrapper, which uses the generic ptr ABI (see
       [is_apply_fn]).  Read the result as ptr regardless of the call-site Fn
       annotation (which may say a concrete scalar like Bool) and let the
       consumer untag via coerce.  void wrappers keep void. *)
    let ret_ty =
      let base = llvm_ret_ty ctx ret_tir in
      if base = "void" then "void" else "ptr"
    in
    let orig_param_llvm_tys = match fn_atom with
      | Tir.AVar v ->
        (match v.Tir.v_ty with
         | Tir.TFn (ps, _) when List.length ps = nargs -> List.map (llvm_ty ctx) ps
         | Tir.TFn _ as ty ->
           (* Uncurry the param type chain for curried calls, collecting
              all parameter types across nested TFn wrappers. *)
           let rec collect_params n t acc =
             if n = 0 then List.rev acc
             else match t with
               | Tir.TFn (ps, ret) ->
                 let take = min n (List.length ps) in
                 let taken = List.filteri (fun i _ -> i < take) ps in
                 collect_params (n - take) ret (List.rev_append (List.map (llvm_ty ctx) taken) acc)
               | _ -> List.rev acc @ List.init n (fun _ -> "ptr")
           in
           collect_params nargs ty []
         | _ -> List.map (fun _ -> "ptr") args)
      | _ -> List.map (fun _ -> "ptr") args
    in
    (* Closure dispatch uses a uniform ptr ABI (the apply wrapper always takes
       ptr params — see is_apply_fn / clo_wrap).  A `double` param type would
       compile the arg into an FP register while the wrapper reads a GP register
       (integer scalars coincide across the two classes, floats do NOT) — so a
       Float closure argument must cross as a BOXED ptr (float-boxing, Stage 2),
       matching coerce's ("double","ptr") arm.  clo_wrap unboxes on the far side
       for named-fn targets; lambda apply bodies unbox lazily via coerce. *)
    let declared_param_llvm_tys = orig_param_llvm_tys in
    let orig_param_llvm_tys =
      List.map (fun t -> if t = "double" || t = "i64" then "ptr" else t) orig_param_llvm_tys in
    let fn_ty_str = Printf.sprintf "%s (%s)" ret_ty
        (String.concat ", " ("ptr" :: orig_param_llvm_tys)) in
    (* Float ARGUMENT boxes created by this call site's own coerce (declared
       param `double`, argument actually emitted as `double` — so the
       ("double","ptr") arm just allocated a march_float_box) are released
       right after the call.  Sole-ownership argument: a callee whose param
       is genuinely `double` unboxes the pointer in its entry prologue and
       never reads it again; a callee whose param slot stayed generic `ptr`
       ([TVar]) takes its OWN reference to a Float box in its prologue
       ([march_clo_param_own]), so whatever it does with the param (drop it,
       store it, hand it back as the result) spends that reference, and the
       call site's is still the box's own.  The box coming back as the RESULT
       (`fn x -> x` at an erased param) is therefore a second reference, not
       an alias of ours: until 2026-09-30 it was, and a pointer-equality guard
       skipped this release for it, while an unused erased param's entry drop
       freed the box under the caller (use-after-free,
       specs/progress/2026-09-30-native-float-arr-fold-unused-elem-double-free.md).
       An argument that was ALREADY `ptr` at rest is never recorded — no box
       was created, and the at-rest box belongs to whoever owns the value.
       Measured before: one leaked box per Float arg per indirect call,
       unbounded (test/native/native_float_box_abi_leak_probe.march). *)
    (* SELF-TAIL-CALL EXEMPTION.  Inside an apply fn, a call through the
       recursive self-binding (defun's [let go = $clo]; the callee variable's
       name is exactly the lambda's source name) is the loop back-edge of a
       local recursive fn.  Emitting ANY instruction between that call and
       the merge/return — even the releases below — defeats LLVM's tail-call
       elimination, and the recursion becomes O(n) real stack frames: a
       measured green-thread stack overflow (SIGBUS) at 20,000 iterations on
       a shape that ran 1,000,000 deep before.  So for a (potential)
       self-call, skip every post-call release and hand the raw ptr result
       through unchanged, exactly as before this fix — those per-iteration
       boxes still leak (the pre-existing behavior; a false positive from
       name shadowing also only leaks).  The real fix for that edge is
       march-level TCO for self-recursive apply fns (native double slots, no
       boxes at all) — tracked in specs/todos. *)
    let is_potential_self_call =
      match fn_atom with
      | Tir.AVar v ->
        (match Tir_names.apply_fn_base ctx.cur_emit_fn with
         | Some base -> base = v.Tir.v_name
         | None -> false)
      | _ -> false
    in
    (* An ERASED argument (a [TVar] variable) may be a Float box at run time:
       Perceus handed the callee a reference to it, which a closure callee
       never consumes, so it is released after the call like the boxes above.
       [march_clo_float_arg] takes the Float test BEFORE the call (a non-Float
       argument is the callee's, and may be freed by the time it returns) and
       yields the box, or null for anything else (a no-op release). *)
    let float_arg_boxes : string list ref = ref [] in
    let orig_arg_strs = List.map2 (fun (decl_ty, pty) a ->
        let (actual_ty, v) = emit_atom ctx a in
        let v' = coerce ctx actual_ty v pty in
        if decl_ty = "double" && actual_ty = "double"
           && not is_potential_self_call then
          float_arg_boxes := v' :: !float_arg_boxes;
        (match a with
         | Tir.AVar { Tir.v_ty = Tir.TVar _; _ }
           when actual_ty = "ptr" && not is_potential_self_call ->
           let fa = fresh ctx "cfa" in
           emit ctx (Printf.sprintf "%s = call ptr @march_clo_float_arg(ptr %s)" fa v');
           float_arg_boxes := fa :: !float_arg_boxes
         | _ -> ());
        if pty = "ptr" then Llvm_ctx.disown_closure_value ctx v';
        pty ^ " " ^ v'
      ) (List.combine declared_param_llvm_tys orig_param_llvm_tys) args in
    Llvm_ctx.disown_closure_value ctx clo_ptr;
    (* [f()] through a closure whose arity is unknown here: see [unit_arg].  A
       zero-parameter apply fn ignores the extra argument register.  Native
       only ([shape_meta] is false on the WASM targets): [call_indirect] checks
       the signature there, so this would trap in [fn -> e], and a
       one-parameter callee traps rather than read garbage. *)
    let pass_unit = nargs = 0 && ctx.shape_meta in
    let fn_ty_str =
      if pass_unit then Printf.sprintf "%s (ptr, ptr)" ret_ty else fn_ty_str in
    let all_arg_strs =
      (Printf.sprintf "ptr %s" clo_ptr :: orig_arg_strs)
      @ (if pass_unit then [ unit_arg ] else []) in
    (* Released unconditionally, even when the callee hands the same box back
       as its result: a callee whose param is erased took its own reference
       to it ([march_clo_param_own]), so the result is a second reference and
       the Float-result release below spends that one. *)
    let release_float_arg_boxes () : unit =
      List.iter (fun b ->
          emit ctx (Printf.sprintf "call void @march_decrc_local(ptr %s)" b))
        !float_arg_boxes;
      float_arg_boxes := []
    in
    if ret_ty = "void" then begin
      emit ctx (Printf.sprintf "call %s %s(%s)"
                  fn_ty_str fn_ptr (String.concat ", " all_arg_strs));
      release_float_arg_boxes ();
      ("i64", "0")
    end else begin
      let r = fresh ctx "cr" in
      emit ctx (Printf.sprintf "%s = call %s %s(%s)"
                  r fn_ty_str fn_ptr (String.concat ", " all_arg_strs));
      release_float_arg_boxes ();
      (* Float RESULT: the value in the erased ptr slot is a march_float_box
         freshly allocated by the callee's return path — either its body's
         ("double","ptr") coerce or clo_wrap_define's double-return arm; a
         flow-through of an argument box re-boxes too whenever the callee's
         param is a real `double` (unbox at entry, re-box at return), and a
         GENERIC flow-through is the callee's own reference
         ([march_clo_param_own]).  Unbox and release
         here, yielding the raw double; a consumer that needs the erased form
         re-boxes fresh (Float is immutable, the copy is unobservable).
         Before: one leaked box per Float-returning indirect call, unbounded
         (the fret_leg of the probe above). *)
      if llvm_ret_ty ctx ret_tir = "double" && not is_potential_self_call then begin
        let d = fresh ctx "crf" in
        emit ctx (Printf.sprintf "%s = call double @march_unbox_float(ptr %s)" d r);
        emit ctx (Printf.sprintf "call void @march_decrc_local(ptr %s)" r);
        ("double", d)
      end else
        (ret_ty, r)
    end

