(** LLVM emission: call-related helpers used by [emit_expr]'s EApp/ECallPtr
    match arms — the `raises`-extern env-routed wrapper, the unresolved-
    interface-method diagnostic guard, and the closure-dispatch trampoline
    generator.

    Wave 3 Task 6 (chunk 2) split: moved verbatim out of [llvm_emit.ml] — same
    discipline as the Wave 3 Task 5 [Llvm_eq]/[Llvm_data]/[Llvm_case] split:
    whole-definition moves, no behavior change, fully-qualified references
    (no [open]).  The EApp/ECallPtr match arms themselves — the general
    call path, the blocking/HCR dispatch, the indirect closure-struct call —
    stay in [llvm_emit.ml]'s [emit_expr] (they are cases of a match, not
    standalone functions; per the brief, "the emit_expr arms stay").  They
    call the helpers below by their qualified names. *)

(* For a `raises` extern declared `: Result(T, E)`, the C binding returns the
   bare Ok payload of type T (not a march_value Result).  This is T. *)
let ok_payload_ty : Tir.ty -> Tir.ty = function
  | Tir.TCon ("Result", [t_ok; _]) -> t_ok
  | t -> t

(** Panic unless [v], an i64 a C extern [sym] returned as an Int, is inside
    Int's 63-bit range (see [Llvm_toplevel.ffi_int_shim_wanted], which does
    the same for a plain extern through a wrapper function).  Leaves the
    builder in the in-range block, whose label it returns (a phi after it
    must name that block, not the one the check started in). *)
let emit_int_range_check ctx ~sym (v : string) : string =
  let t = Llvm_ctx.fresh ctx "i63t" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = shl i64 %s, 1" t v);
  let n = Llvm_ctx.fresh ctx "i63n" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = ashr i64 %s, 1" n t);
  let ok = Llvm_ctx.fresh ctx "i63ok" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp eq i64 %s, %s" ok n v);
  let bad = Llvm_ctx.fresh_block ctx "i63_bad" in
  let good = Llvm_ctx.fresh_block ctx "i63_good" in
  Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s" ok good bad);
  Llvm_ctx.emit_label ctx bad;
  let name = Llvm_ctx.intern_string ctx sym in
  Llvm_ctx.emit ctx (Printf.sprintf "call void @march_ffi_int_range_panic(ptr %s, i64 %s)" name v);
  Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" good);
  Llvm_ctx.emit_label ctx good;
  good

(** Emit the call-site dispatch for a `blocking` extern.

    Marshals the args into a stack i64 array and runs the C call on a dedicated
    OS thread via [march_run_blocking_*], while the calling green thread
    cooperatively yields.  Int/ptr args only (GP-register trampoline).

    Shared by BOTH call-emission paths.  It must be, and the [ECallPtr] caller
    is not optional: [defun] rewrites extern calls into [ECallPtr] depending on
    how the call is written, so a `blocking` extern reached that way would
    otherwise compile to a plain direct call and run INLINE on the green
    thread's stack.  That silently blocks the whole scheduler OS thread, and
    once every scheduler thread is parked inside such a call the runtime
    deadlocks: runnable green threads (including the ones that would release
    the blocked callees) can never be dispatched.  The `raises` externs already
    have a matching dedicated [ECallPtr] arm for exactly the same reason. *)
let emit_blocking_call ?(int_ret = false) ctx ~fname ~ret_ty ~arg_pairs ~resolved_name
    : string * string =
  let n   = List.length arg_pairs in
  let cap = if n = 0 then 1 else n in
  let arr = Llvm_ctx.fresh ctx "blkargs" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = alloca [%d x i64]" arr cap);
  List.iteri (fun i (ty, v) ->
    let iv = match ty with
      | "i64" -> v
      | "ptr" -> let t = Llvm_ctx.fresh ctx "blki" in
                 Llvm_ctx.emit ctx
                   (Printf.sprintf "%s = ptrtoint ptr %s to i64" t v); t
      | other ->
        failwith (Printf.sprintf
          "blocking extern `%s`: argument type %s is not supported \
           (Int/Bool/pointer args only)" resolved_name other)
    in
    let slot = Llvm_ctx.fresh ctx "blkslot" in
    Llvm_ctx.emit ctx (Printf.sprintf
      "%s = getelementptr [%d x i64], ptr %s, i64 0, i64 %d" slot cap arr i);
    Llvm_ctx.emit ctx (Printf.sprintf "store i64 %s, ptr %s" iv slot)
  ) arg_pairs;
  let helper, hret =
    if ret_ty = "double" then "march_run_blocking_d", "double"
    else "march_run_blocking_i", "i64" in
  let r = Llvm_ctx.fresh ctx "blkr" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = call %s @%s(ptr @%s, ptr %s, i32 %d)"
              r hret helper fname arr n);
  if int_ret then ignore (emit_int_range_check ctx ~sym:fname r);
  (match ret_ty with
   | "void" -> ("i64", "0")
   | "ptr"  -> let p = Llvm_ctx.fresh ctx "blkp" in
               Llvm_ctx.emit ctx
                 (Printf.sprintf "%s = inttoptr i64 %s to ptr" p r); ("ptr", p)
   | _      -> (ret_ty, r))

(** Emit the call-site wrapper for a `raises` extern (env-routed error protocol).
    The C binding [fname] takes a hidden march_env* first param and returns the
    bare Ok payload (T of Result(T,E) = [ret_tir]); to fail it calls
    march_raise(env, e).  We pass a stack { i64 raised; i64 err }, call, then
    materialize Ok(payload) / Err(env.err).  Result is boxed → returns ("ptr",_).
    [arg_pairs] are the (llty, value) pairs for the binding's own (non-env) args. *)
let emit_raises_wrapper ctx ~fname ~ret_tir ~arg_pairs : string * string =
  let env = Llvm_ctx.fresh ctx "env" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = alloca { i64, i64 }" env);
  let rslot = Llvm_ctx.fresh ctx "envraised" in
  Llvm_ctx.emit ctx (Printf.sprintf
    "%s = getelementptr { i64, i64 }, ptr %s, i64 0, i32 0" rslot env);
  Llvm_ctx.emit ctx (Printf.sprintf "store i64 0, ptr %s" rslot);
  let t_ok = ok_payload_ty ret_tir in
  let payload_llty = Llvm_ctx.llvm_ret_ty ctx t_ok in
  let call_args =
    String.concat ", "
      (Printf.sprintf "ptr %s" env
       :: List.map (fun (ty, v) -> Printf.sprintf "%s %s" ty v) arg_pairs) in
  let payload =
    if payload_llty = "void" then begin
      Llvm_ctx.emit ctx (Printf.sprintf "call void @%s(%s)" fname call_args); "0"
    end else begin
      let p = Llvm_ctx.fresh ctx "okpay" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = call %s @%s(%s)" p payload_llty fname call_args); p
    end in
  let raisedv = Llvm_ctx.fresh ctx "raised" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = load i64, ptr %s" raisedv rslot);
  let cond = Llvm_ctx.fresh ctx "rcond" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = icmp ne i64 %s, 0" cond raisedv);
  let err_lbl = Llvm_ctx.fresh_block ctx "raise_err" in
  let ok_lbl  = Llvm_ctx.fresh_block ctx "raise_ok" in
  let mrg_lbl = Llvm_ctx.fresh_block ctx "raise_merge" in
  Llvm_ctx.emit_term ctx (Printf.sprintf "br i1 %s, label %%%s, label %%%s" cond err_lbl ok_lbl);
  (* Err: materialize Err(env.err) *)
  Llvm_ctx.emit_label ctx err_lbl;
  let errslot = Llvm_ctx.fresh ctx "enverr" in
  Llvm_ctx.emit ctx (Printf.sprintf
    "%s = getelementptr { i64, i64 }, ptr %s, i64 0, i32 1" errslot env);
  let errv = Llvm_ctx.fresh ctx "errv" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = load i64, ptr %s" errv errslot);
  let eres = Llvm_ctx.fresh ctx "eres" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = call ptr @march_err(i64 %s)" eres errv);
  Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" mrg_lbl);
  (* Ok: convert the bare payload to a march_value, then Ok(payload) *)
  Llvm_ctx.emit_label ctx ok_lbl;
  let ok_pred =
    if t_ok = Tir.TInt then emit_int_range_check ctx ~sym:fname payload else ok_lbl in
  let okval = (match t_ok with
    | Tir.TInt | Tir.TBool | Tir.TUnit ->
      (* tag a raw scalar into a march_value: (v << 1) | 1 -- a plain shl,
         see [Llvm_ctx.emit_tag_scalar] *)
      let sh = Llvm_ctx.fresh ctx "oksh" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = shl i64 %s, 1" sh payload);
      let tg = Llvm_ctx.fresh ctx "oktag" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = or i64 %s, 1" tg sh); tg
    | Tir.TFloat ->
      (* the bare payload is a double; the Result Ok slot holds the raw IEEE
         bits (Result is a plain boxed ADT — no extra boxing for Float). *)
      let bits = Llvm_ctx.fresh ctx "okfbits" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = call i64 @march_make_float(double %s)" bits payload); bits
    | _ ->
      (* heap/String/record/variant: the payload word is already a value *)
      let pi = Llvm_ctx.fresh ctx "okp2i" in
      Llvm_ctx.emit ctx (Printf.sprintf "%s = ptrtoint ptr %s to i64" pi payload); pi) in
  let ores = Llvm_ctx.fresh ctx "ores" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = call ptr @march_ok(i64 %s)" ores okval);
  Llvm_ctx.emit_term ctx (Printf.sprintf "br label %%%s" mrg_lbl);
  Llvm_ctx.emit_label ctx mrg_lbl;
  let result = Llvm_ctx.fresh ctx "raise_r" in
  Llvm_ctx.emit ctx (Printf.sprintf "%s = phi ptr [ %s, %%%s ], [ %s, %%%s ]"
              result eres err_lbl ores ok_pred);
  ("ptr", result)

(* Wave 2 Task 1 defense-in-depth: a bare (unqualified, unresolved) callee
   name that exactly matches the dot-suffix of one or more registered
   interface-impl-mangled names ("Iface$Type.method") is the exact
   recurrence signature of the println-of-list miscompile — mono.ml failed
   to resolve a nested interface-method call (e.g. the `show(x)` inside
   `impl Show(List(a)) when Show(a)`), and it survived to codegen as a bare
   call.  unqualified_fns deliberately excludes these mangled names (see
   the population site in emit_module), so such a call would otherwise
   silently fall through to an unresolved `declare` that either fails at
   link time with a cryptic "undefined symbol" or — worse — coincidentally
   resolves against some unrelated same-named top-level fn.  Fail LOUDLY
   instead, naming the unresolved symbol and the candidate impls, so this
   can never again silently mis-bind to the wrong impl.

   Called from BOTH unqualified_fns consumers — the general EApp call path
   and the ECallPtr no-var-slot catch-all — with the same message, so any
   future refinement of this check lands in both. *)

(* An unresolved interface-method call with >=2 candidate impls is (since
   Mono's [return_position_single_impl] fallback) a USER error, not a
   compiler bug: a return-position-dispatched method (derive Json's
   `from_json`) called where the result type is an unpinned TVar, so no
   pass can soundly pick an impl.  Raised instead of [failwith] so
   bin/main.ml can render it as a clean diagnostic (exit 1) rather than an
   internal-compiler-error report (exit 3). *)
exception Ambiguous_iface_call of string

(* A direct call whose callee is neither a function in the module
   ([top_fns]), an extern ([extern_map]), a C runtime symbol (["march_"]
   prefix) nor a runtime builtin ([Builtin_table]).  The emitter used to
   [declare] such a name and let the linker fail (or resolve it to an
   unrelated same-named C symbol); it is now a compile-time error.  The
   message names the callee and the enclosing function: TIR carries no
   source spans. *)
exception Unknown_callee of string

let unknown_callee ctx (name : string) : 'a =
  let where =
    if ctx.Llvm_ctx.cur_emit_fn = "" then ""
    else Printf.sprintf " (called from `%s`)" ctx.Llvm_ctx.cur_emit_fn
  in
  raise (Unknown_callee (Printf.sprintf
    "`%s`%s is not a function in scope and not a runtime builtin" name where))

(** The one surviving on-use forward [declare]: a JIT fragment's call to a
    function an earlier fragment compiled ([Llvm_ctx.is_repl_prior_fn]),
    typed from the call site and resolved by dlopen.  Deduped per module. *)
let declare_prior_fragment_fn ctx ~(fname : string) ~(ret_ty : string)
    ~(arg_pairs : (string * string) list) : unit =
  if not (Hashtbl.mem ctx.Llvm_ctx.unknown_decls fname) then begin
    Hashtbl.replace ctx.Llvm_ctx.unknown_decls fname ();
    let param_strs = List.mapi (fun i (ty, _) ->
        Printf.sprintf "%s %%arg%d" ty i) arg_pairs in
    Buffer.add_string ctx.Llvm_ctx.preamble
      (Printf.sprintf "declare %s @%s(%s)\n" ret_ty fname
         (String.concat ", " param_strs))
  end

(** The emitter's "is this direct callee known?" test, shared by the
    general-call arm and the global-[ECallPtr] arm.  [v_name] is the callee
    as written in TIR (builtins are bare names), [resolved_name] its
    module-qualified form, [fname] the C symbol it mangles to. *)
let is_known_callee ctx ~(v_name : string) ~(resolved_name : string)
    ~(fname : string) : bool =
  Hashtbl.mem ctx.Llvm_ctx.top_fns resolved_name
  || Hashtbl.mem ctx.Llvm_ctx.extern_map resolved_name
  (* Runtime symbols lowering calls by their C name; declared by the
     preamble, so an undeclared one is an LLVM "undefined value" error, not
     a silent link. *)
  || Tir_names.has_runtime_prefix fname
  || Builtin_table.is_builtin v_name

(** Concrete type name of an unresolved call's dispatch argument, or [None]
    if it is erased.  The distinction decides which of the two very different
    failures below the user is actually looking at. *)
let dispatch_arg_type_name (args : Tir.atom list) : string option =
  match args with
  | Tir.AVar v :: _ ->
    (match v.Tir.v_ty with
     | Tir.TCon (n, _) -> Some n
     | _ -> None)
  | Tir.ALit (March_ast.Ast.LitInt _) :: _ -> Some "Int"
  | Tir.ALit (March_ast.Ast.LitFloat _) :: _ -> Some "Float"
  | Tir.ALit (March_ast.Ast.LitString _) :: _ -> Some "String"
  | Tir.ALit (March_ast.Ast.LitBool _) :: _ -> Some "Bool"
  | _ -> None

let fail_if_unresolved_iface_method ?(args : Tir.atom list = [])
    ctx (bare_name : string) : unit =
  let candidates =
    Hashtbl.fold (fun name _ acc ->
        if Tir_names.is_iface_mangled name then
          match String.rindex_opt name '.' with
          | Some i ->
            let suffix = String.sub name (i + 1) (String.length name - i - 1) in
            if suffix = bare_name then name :: acc else acc
          | None -> acc
        else acc)
      ctx.Llvm_ctx.top_fns []
  in
  (* The impls may have been dropped from top_fns entirely (nothing else
     referenced them, so mono's reachability walk never enqueued them) —
     consult the lowering-time dispatch table too, so the ambiguous-call
     shape gets this diagnostic instead of a raw `Undefined symbols:
     _from_json` linker error. *)
  let candidates =
    if candidates <> [] then candidates
    else
      let rec find name =
        match Hashtbl.find_opt (Lower_state.get_iface_methods ()) name with
        | Some impls ->
          List.fold_left (fun acc (_, m) ->
              if List.mem m acc then acc else m :: acc) [] impls
          |> List.rev
        | None ->
          (match String.index_opt name '.' with
           | None -> []
           | Some i -> find (String.sub name (i + 1) (String.length name - i - 1)))
      in
      find bare_name
  in
  (* The standard library's own impls (an eagerly loaded `@[endpoints]`
     protocol's codecs, [Mono.stdlib_impl_syms]) are not what a user's call
     was after: a diagnostic about the user's call lists the program's own
     candidates, and the stdlib's only when there are no others. *)
  let candidates =
    match List.filter (fun c -> not (Hashtbl.mem Mono.stdlib_impl_syms c)) candidates with
    | [] -> if bare_name = "to_json" then [] else candidates
    | own -> own
  in
  (* `to_json` with NO JsonTo impl anywhere in the program: no candidate list,
     so the branch below never ran and the bare builtin reached the linker as
     `Undefined symbols: _to_json`.  The builtin has no generic compiled
     implementation (the interpreter's is a runtime impl-table lookup that
     fails the same way, "to_json: no Json derive for type Int"), so a call
     that got here names a type without a codec.  Say so. *)
  if candidates = [] && bare_name = "to_json" then begin
    let tname =
      match args with
      | Tir.AVar v :: _ ->
        (match v.Tir.v_ty with
         | Tir.TCon (n, _) -> Some n
         | Tir.TInt -> Some "Int" | Tir.TFloat -> Some "Float"
         | Tir.TString -> Some "String" | Tir.TBool -> Some "Bool"
         | Tir.TUnit -> Some "Unit"
         | _ -> None)
      | Tir.ALit (March_ast.Ast.LitInt _) :: _ -> Some "Int"
      | Tir.ALit (March_ast.Ast.LitFloat _) :: _ -> Some "Float"
      | Tir.ALit (March_ast.Ast.LitString _) :: _ -> Some "String"
      | Tir.ALit (March_ast.Ast.LitBool _) :: _ -> Some "Bool"
      | _ -> None
    in
    let what = match tname with
      | Some t -> Printf.sprintf "type `%s`" t
      | None -> "this argument's type"
    in
    let fix = match tname with
      | Some ("Int" | "Float" | "String" | "Bool" | "Unit") ->
        "A primitive has no codec to derive; build the `JsonValue` directly \
         (Json.Number, Json.Str, Json.Bool, Json.Null)."
      | Some t ->
        Printf.sprintf "Add one next to the type's declaration:\n  derive Json for %s" t
      | None -> "Add `derive Json for <Type>` next to the type's declaration."
    in
    raise (Ambiguous_iface_call (Printf.sprintf
      "no `JsonTo` implementation for %s, which the call to `to_json` needs \
       (no type outside the standard library derives `Json`).\n%s"
      what fix))
  end;
  if candidates <> [] then begin
    (* Two failures wear the same shape here and must not wear the same
       message.  If the dispatch ARGUMENT's type is concrete, nothing is
       ambiguous: there is no impl for that type, and listing twenty impls of
       other types describes a problem the user does not have.  Only an erased
       dispatch position — the `from_json` return-type shape — is a genuine
       ambiguity. *)
    let iface_of m =
      match String.index_opt m '$' with
      | Some i -> Some (String.sub m 0 i)
      | None -> None
    in
    (* `from_json`'s family dispatches on the RESULT type, so its first
       argument is NOT the dispatch position and "no impl for the argument's
       type" would be a confidently wrong claim about it.  Those keep the
       ambiguity wording, which is what it was written for. *)
    let return_position =
      List.exists (fun c ->
          let n = String.length "JsonFrom" in
          String.length c >= n && String.sub c 0 n = "JsonFrom") candidates
    in
    match (if return_position then None else dispatch_arg_type_name args) with
    | Some tname when not (List.exists (fun c ->
        (* An impl for this very type IS in the candidate list: then the
           argument type is not the reason the call failed, and the ambiguity
           wording is the honest one after all. *)
        match String.index_opt c '$', String.rindex_opt c '.' with
        | Some i, Some j -> String.sub c (i + 1) (j - i - 1) = tname
        | _ -> false) candidates) ->
      let iface = match List.filter_map iface_of candidates with
        | i :: _ -> i
        | [] -> "?"
      in
      (* `derive` only exists for the built-in derivable interfaces
         (Desugar_derive's supported set); suggesting it for a user-declared
         interface would send the reader to a diagnostic that says the derive
         target is unknown. *)
      let derivable =
        List.mem iface ["Eq"; "Show"; "Hash"; "Ord"; "Json"] in
      raise (Ambiguous_iface_call (Printf.sprintf
        "no `%s` implementation for type `%s`, which the call to `%s` needs \
         here.\n\
         %d implementation%s of `%s` %s in scope (%s), none of them for `%s`.\n\
         Add one next to the type's declaration:\n\
        \  %s"
        iface tname bare_name
        (List.length candidates) (if List.length candidates = 1 then "" else "s")
        bare_name (if List.length candidates = 1 then "is" else "are")
        (String.concat ", " candidates) tname
        (if derivable then
           Printf.sprintf "derive %s for %s\n     (or `impl %s(%s) do ... end` \
                           for a hand-written one)" iface tname iface tname
         else Printf.sprintf "impl %s(%s) do ... end" iface tname)))
    | _ ->
      raise (Ambiguous_iface_call (Printf.sprintf
        "ambiguous interface-method call to `%s`: %d implementations are in \
         scope (%s) and the call site's types do not determine which one \
         applies.\n\
         This method dispatches on a position that is not concrete at this \
         call site (for `from_json`-style methods, the RESULT type). \
         Restructure so only one implementation is in scope for the call — \
         e.g. keep one `derive`/`impl` per module — or route the call through \
         a helper defined next to the intended type's `derive`/`impl`."
        bare_name (List.length candidates) (String.concat ", " candidates)))
  end

(** Emit a `$clo_wrap` trampoline that forwards to [fn_name] and returns the
    result in the generic ptr ABI shared by all closure dispatch (see
    [is_apply_fn]).  A closure struct's fn-pointer is type-erased, so a thin
    closure wrapping a named function MUST present the same ptr ABI as a lambda
    apply wrapper — otherwise the ECallPtr dispatch (which reads ptr) would
    misread a concrete `i64`/`double` return (e.g. a Bool-returning predicate
    passed to List.filter, read back tagged and inverted).  Scalars are tagged
    `(n<<1)|1` and floats bitcast into the ptr slot; the consumer untags via the
    usual ptr->scalar coerce.  void wrappers carry no value (ret ptr null).

    [~drop_clo:true] adds the callee-side release of the closure the caller
    transferred in — the same ownership contract every TIR apply fn follows via
    [Perceus.insert_apply_fn_clo_drop] and the param-0 pin in
    [Borrow.infer_module].  A `$clo_wrap` is NOT a TIR function (it is
    synthesized here, at emission), so Perceus can never reach it and the drop
    has to be emitted by hand.  Set only under the REPL/JIT: natively
    [Llvm_emit.static_closure_ok] routes a top-level function value to one
    immortal global that must never be released, whereas under [ctx.repl] each
    materialization is a real [march_alloc] that otherwise leaks (measured at
    exactly one leaked object per materialization).  Dropping at entry is safe
    because the wrapper never reads [%_clo] again — it captures nothing, and
    the dispatch already loaded the code pointer before the call. *)
(* The uniform-ptr ABI parameter types a [$clo_wrap] presents, derived from the
   concrete target's param types.  Shared by [clo_wrap_define] (which emits the
   definition) and [clo_wrap_declare] (which emits a matching declaration) so
   the two can never drift: `double`/`i64` cross BOXED/TAGGED as `ptr`. *)
let clo_wrap_param_tys (param_ltys : string list) =
  List.map (fun t -> if t = "double" || t = "i64" then "ptr" else t) param_ltys

(** External declaration of a [$clo_wrap] trampoline defined in ANOTHER LLVM
    module.  Under the REPL/JIT a session compiles many fragments into one
    symbol namespace (ORC's shared JITDylib), so only the FIRST fragment that
    needs a given wrapper may [clo_wrap_define] it — every later fragment
    references the same symbol through this declaration.  The signature must
    match [clo_wrap_define]'s exactly: `ptr` return (the generic closure-call
    ABI), leading `ptr %_clo`, then [clo_wrap_param_tys] of the target's
    params.  Works on both JIT backends: with clang each fragment is its own
    .so and the declare binds at dlopen via -undefined dynamic_lookup; with
    ORC it resolves inside the shared JITDylib. *)
let clo_wrap_declare wrap_name (param_ltys : string list) =
  Printf.sprintf "declare ptr @%s(%s)\n\n" wrap_name
    (String.concat ", " ("ptr" :: clo_wrap_param_tys param_ltys))

(* The synthesized deep-drop function ([Drop.run], `__drop$<mangled type>`)
   for a parameter type, if this module defines one.  [has_fn] answers whether
   a function of that name exists in the module being emitted; a REPL fragment
   may not carry it, and then the shallow release below is all there is. *)
let deep_drop_name ~(has_fn : string -> bool) (ty : Tir.ty) : string option =
  let name = Tir_names.drop_fn_prefix ^ Drop.mangle ty in
  if has_fn name then Some name else None

let clo_wrap_define ?(wasm32 = false) ?(frame_epoch = false) ?(drop_clo = false) ?(borrowed = []) ?(own_float = true)
    ?(deep_drops = []) wrap_name (param_ltys : string list) target_ret fn_name =
  let arg_names = List.mapi (fun i _ -> Printf.sprintf "%%a%d" i) param_ltys in
  (* A closure call consumes its heap arguments ([Clo_flags]), but the target
     is an ordinary function that may BORROW one, so the trampoline releases
     those after forwarding.  [borrowed] is the target's per-parameter modes
     ([Clo_flags.borrowed_params]); empty when unknown, which releases nothing.
     A Float or Int parameter is never released: it crosses unboxed/tagged, and
     a Float box stays the caller's.

     The release must be DEEP when the type has a synthesized drop
     ([deep_drops], per parameter, from [deep_drop_name]): a bare march_decrc
     frees one cell and orphans its children, and this trampoline is emitted
     as raw IR after [Drop.run], so that pass can never rewrite it.  Measured
     before this: HttpServer.listen's `release_conn : Conn -> Unit` (an
     unused, hence borrowed, parameter) freed the 120-byte Conn record and
     leaked its strings and header cells, ~0.5 KiB per HTTP request. *)
  let releases =
    List.concat (List.mapi (fun i (ty, name) ->
        match List.nth_opt borrowed i with
        | Some true when ty <> "double" && ty <> "i64" ->
          (match List.nth_opt deep_drops i with
           | Some (Some drop_fn) ->
             [Printf.sprintf "  call void @%s(ptr %s)\n" drop_fn name]
           | _ ->
             [Printf.sprintf "  call void @march_decrc(ptr %s)\n" name])
        | _ -> [])
      (List.combine param_ltys arg_names))
    |> String.concat "" in
  (* Closure dispatch uses a uniform ptr ABI (see is_apply_fn / the ECallPtr
     call site).  A `double` param would land in an FP register while the
     dispatch reads a GP register — integer scalars coincide across the two
     classes, floats do NOT — so a Float param crosses BOXED as a ptr
     (float-boxing, Stage 2).  The wrapper takes ptr and UNBOXES to double
     before forwarding to the concrete target; likewise a Float return is BOXED
     before entering the erased ptr ABI. *)
  let wrapper_tys = clo_wrap_param_tys param_ltys in
  let decl_str =
    String.concat ", "
      ("ptr %_clo" :: List.map2 (fun t n -> t ^ " " ^ n) wrapper_tys arg_names) in
  let prologue = Buffer.create 64 in
  let call_arg_strs =
    List.map2 (fun target_ty name ->
        if target_ty = "double" then begin
          let d = name ^ "d" in
          Buffer.add_string prologue
            (Printf.sprintf "  %s = call double @march_unbox_float(ptr %s)\n" d name);
          "double " ^ d
        end else if target_ty = "i64" then begin
          (* Int/Bool param arrives TAGGED (uniform ptr ABI, boundaries A+B) —
             conditionally untag (ashr iff odd) to the raw i64 the concrete
             target expects. *)
          let i = name ^ "i" and a = name ^ "a" and c = name ^ "c"
          and s = name ^ "s" and u = name ^ "u" in
          if wasm32 then
            (* wasm32: the slot word may be an Int box
               ([Llvm_builtins.wasm32_int_slot_helpers]). *)
            Printf.bprintf prologue "  %s = call i64 @march_wasm_untag_int(ptr %s)\n" u name
          else begin
          Buffer.add_string prologue (Printf.sprintf
            "  %s = ptrtoint ptr %s to i64\n  %s = and i64 %s, 1\n  \
             %s = icmp ne i64 %s, 0\n"
            i name a i c a);
          Llvm_ctx.emit_untag_shift
            ~emit:(Printf.bprintf prologue "  %s\n") ~dst:s i;
          Printf.bprintf prologue "  %s = select i1 %s, i64 %s, i64 %s\n" u c s i
          end;
          "i64 " ^ u
        end else begin
          (* A `ptr` param may carry a Float box, which the caller keeps
             ([Clo_flags]) while the target may consume it or the [releases]
             below drop it: take this call's own reference first, exactly as
             an erased apply-fn param does ([march_clo_param_own]); a no-op
             for any other value.  [own_float] is false for an actor's
             dispatch/on_stop trampoline, whose runtime caller hands over no
             reference at all (see [Llvm_emit.clo_wrap_borrowed]). *)
          if own_float && target_ty = "ptr" then
            Buffer.add_string prologue
              (Printf.sprintf "  call void @march_clo_param_own(ptr %s)\n" name);
          target_ty ^ " " ^ name
        end)
      param_ltys arg_names in
  let call_args = String.concat ", " call_arg_strs in
  let releases = releases ^ (if frame_epoch then "  call void @march_frame_leave()\n" else "") in
  let pro =
    (if frame_epoch then "  call void @march_clo_frame_enter(ptr %_clo)\n" else "") ^
    (if drop_clo then "  call void @march_decrc(ptr %_clo)\n" else "")
    ^ Buffer.contents prologue
  in
  if target_ret = "void" then
    Printf.sprintf
      "define ptr @%s(%s) alwaysinline {\nentry:\n%s  call void @%s(%s)\n%s  ret ptr null\n}\n\n"
      wrap_name decl_str pro fn_name call_args releases
  else if target_ret = "ptr" then
    Printf.sprintf
      "define ptr @%s(%s) alwaysinline {\nentry:\n%s  %%r = call ptr @%s(%s)\n%s  ret ptr %%r\n}\n\n"
      wrap_name decl_str pro fn_name call_args releases
  else if target_ret = "double" then
    Printf.sprintf
      "define ptr @%s(%s) alwaysinline {\nentry:\n%s  %%r = call double @%s(%s)\n%s  \
       %%rp = call ptr @march_alloc_float(double %%r)\n  \
       ret ptr %%rp\n}\n\n"
      wrap_name decl_str pro fn_name call_args releases
  else if wasm32 then
    (* scalar (i64) on wasm32: the slot word, boxed when it does not fit
       31 bits ([Llvm_builtins.wasm32_int_slot_helpers]). *)
    Printf.sprintf
      "define ptr @%s(%s) alwaysinline {\nentry:\n%s  %%r = call %s @%s(%s)\n%s  \
       %%rp = call ptr @march_wasm_tag_int(i64 %%r)\n  ret ptr %%rp\n}\n\n"
      wrap_name decl_str pro target_ret fn_name call_args releases
  else
    (* scalar (i64): tag as (n<<1)|1 so the dispatch's conditional untag
       recovers it.  A plain shl: the callee returns its Int BARE (lazy
       normalisation, [Llvm_ctx.emit_tag_scalar]), and the shift is what
       drops its unspecified bit 63. *)
    Printf.sprintf
      "define ptr @%s(%s) alwaysinline {\nentry:\n%s  %%r = call %s @%s(%s)\n%s  \
       %%rs = shl i64 %%r, 1\n  %%rt = or i64 %%rs, 1\n  \
       %%rp = inttoptr i64 %%rt to ptr\n  ret ptr %%rp\n}\n\n"
      wrap_name decl_str pro target_ret fn_name call_args releases
