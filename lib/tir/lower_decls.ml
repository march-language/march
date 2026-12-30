(** Declaration lowering: function/type defs, TIR variable renaming, extern
    declarations, and the lazy stdlib-module loader (Wave 3 Task 9: split
    out of [Lower]).

    Moved verbatim from lower.ml's "Declaration lowering" and "Qualified
    module lowering" sections. All functions here call [Lower_match]'s
    [lower_expr] wrapper (itself forwarding to lower.ml's [lower_expr] via
    the forward ref installed by [Lower_match.install_lower_expr]) strictly
    ONE WAY — nothing in lower.ml's [lower_expr] calls back into this
    module, so unlike [lower_match.ml] this file needs no forward-ref
    wiring of its own. *)

module Ast = March_ast.Ast

(* ── TIR renaming ───────────────────────────────────────────────── *)

(** Rename [AVar] atoms whose [v_name] appears in [names] by prefixing with
    [prefix].  Used when lowering [DMod] inner functions to rewrite unqualified
    intra-module call sites (e.g. [from_string] → [IOList.from_string]).

    Scope-aware: a local binder with the same name as a module function
    (a fn parameter, [ELet]/[ELetRec] binding, or [ECase] branch variable)
    shadows it — references to the shadowed name are left untouched within
    the binder's scope.  Without this, e.g. a parameter named [fields] in a
    module that also defines [fn fields(...)] had its body references
    rewritten to the qualified global, which the emitter then compiled as a
    zero-arg module-constant call ([call ptr @Mod.fields()]). *)
let rename_tir_vars (prefix : string) (names : string list) (fn : Tir.fn_def) : Tir.fn_def =
  let module SSet = Set.Make (String) in
  (* [names] as a table: it is consulted once per variable occurrence, and a
     stdlib module has hundreds of names. *)
  let name_tbl : (string, unit) Hashtbl.t = Hashtbl.create (2 * List.length names + 1) in
  List.iter (fun n -> Hashtbl.replace name_tbl n ()) names;
  let rename_var bound (v : Tir.var) : Tir.var =
    if Hashtbl.mem name_tbl v.Tir.v_name && not (SSet.mem v.Tir.v_name bound)
    then
      (* The qualified name may be one an entry-module fn is defined under
         distinctly ([Lower_state._entry_builtin_shadows]: `List.sum_int` ->
         `List.sum_int$u`), or a library module's fn named like an interface
         method ([Lower_state._library_shadows]); the table is empty in the
         stdlib. *)
      let q = prefix ^ v.Tir.v_name in
      let q = match Hashtbl.find_opt !Lower_state._builtin_shadows q with
        | Some renamed -> renamed
        | None -> q in
      { v with Tir.v_name = q }
    else v
  in
  let rename_atom bound = function
    | Tir.AVar v -> Tir.AVar (rename_var bound v)
    | a -> a
  in
  let add_params bound (params : Tir.var list) =
    List.fold_left (fun acc (p : Tir.var) -> SSet.add p.Tir.v_name acc) bound params
  in
  let rec rename_expr bound = function
    | Tir.EAtom a        -> Tir.EAtom (rename_atom bound a)
    | Tir.EApp (v, args) -> Tir.EApp (rename_var bound v, List.map (rename_atom bound) args)
    | Tir.ECallPtr (f, args) -> Tir.ECallPtr (rename_atom bound f, List.map (rename_atom bound) args)
    | Tir.ELet (v, e1, e2) ->
      Tir.ELet (v, rename_expr bound e1, rename_expr (SSet.add v.Tir.v_name bound) e2)
    | Tir.ELetRec (fns, body) ->
      let bound' = List.fold_left (fun acc (f : Tir.fn_def) ->
          SSet.add f.Tir.fn_name acc) bound fns in
      Tir.ELetRec (List.map (rename_fn bound') fns, rename_expr bound' body)
    | Tir.ECase (scrut, branches, def) ->
      Tir.ECase (rename_atom bound scrut,
                 List.map (fun br ->
                     let bound' = add_params bound br.Tir.br_vars in
                     { br with Tir.br_body = rename_expr bound' br.Tir.br_body }) branches,
                 Option.map (rename_expr bound) def)
    | Tir.ETuple atoms   -> Tir.ETuple (List.map (rename_atom bound) atoms)
    | Tir.ERecord fields -> Tir.ERecord (List.map (fun (k, a) -> (k, rename_atom bound a)) fields)
    | Tir.EField (a, f)  -> Tir.EField (rename_atom bound a, f)
    | Tir.EUpdate (a, fields) ->
      Tir.EUpdate (rename_atom bound a, List.map (fun (k, v) -> (k, rename_atom bound v)) fields)
    | Tir.EAlloc (ty, args)      -> Tir.EAlloc (ty, List.map (rename_atom bound) args)
    | Tir.EStackAlloc (ty, args) -> Tir.EStackAlloc (ty, List.map (rename_atom bound) args)
    | Tir.EFree a   -> Tir.EFree (rename_atom bound a)
    | Tir.EIncRC a       -> Tir.EIncRC (rename_atom bound a)
    | Tir.EDecRC a       -> Tir.EDecRC (rename_atom bound a)
    | Tir.EAtomicIncRC a -> Tir.EAtomicIncRC (rename_atom bound a)
    | Tir.EAtomicDecRC a -> Tir.EAtomicDecRC (rename_atom bound a)
    | Tir.EReuse (a, ty, args) -> Tir.EReuse (rename_atom bound a, ty, List.map (rename_atom bound) args)
    | Tir.EAllocHole (tok, ty, args, hole) ->
      Tir.EAllocHole (Option.map (rename_atom bound) tok, ty,
                      List.map (rename_atom bound) args, hole)
    | Tir.ESetField (o, i, v) ->
      Tir.ESetField (rename_atom bound o, i, rename_atom bound v)
    | Tir.ESeq (e1, e2) -> Tir.ESeq (rename_expr bound e1, rename_expr bound e2)
  and rename_fn bound (f : Tir.fn_def) : Tir.fn_def =
    let bound' = add_params bound f.Tir.fn_params in
    { f with Tir.fn_body = rename_expr bound' f.Tir.fn_body }
  in
  rename_fn SSet.empty fn

(** [rename_tir_vars] for a fn lowered inside a NESTED module: qualify bare
    references to the fns of the module itself AND of every lexically
    enclosing module.  [scopes] is innermost-first [(prefix, names)] — the
    declaring module's own level, then its parent, and so on (the entry
    module's unprefixed top level is never in it: its fns keep bare names).

    Applying the levels innermost-first gives lexical shadowing for free: once
    the inner pass has rewritten [f] to [Outer.Inner.f], the outer pass (whose
    [names] are bare) can no longer match it, so an inner fn shadows an outer
    one of the same name.  Before this only the innermost level was applied,
    so a nested module's bare call to an enclosing module's fn stayed bare and
    a compiled program failed to link (`_helper` undefined).
    specs/progress/2026-09-25-nested-module-parent-call.md *)
let rename_scoped_vars (scopes : (string * string list) list) (fn : Tir.fn_def) : Tir.fn_def =
  List.fold_left (fun fn (prefix, names) ->
      if prefix <> "" && names <> [] then rename_tir_vars prefix names fn else fn)
    fn scopes

(** The fns of every submodule nested (at any depth) in [decls], spelled
    RELATIVE to the module [decls] belong to: [A.f], [A.B.g].  A module's
    scope in [rename_scoped_vars] carries these next to its own bare fn
    names, so a nested module's qualified call to a SIBLING submodule
    ([mod Outer do mod A ... end mod B do fn g() do A.f() end end end]) is
    qualified with the enclosing prefix ([Outer.A.f]) exactly as a bare call
    to a parent fn is.  Before, it stayed [A.f], which names no module, and
    the compiled program failed to link (`@A.f` undefined); the typechecker
    and the interpreter resolved it lexically.  The entry module's own
    top level is unprefixed, so its children's [A.f] already matched; the
    bug needed one more level of nesting, or any stdlib / MARCH_LIB_PATH
    module (every `@[endpoints]` protocol inside one: its role modules call
    their siblings [P_Msg] and [P_Run]).
    specs/progress/2026-09-28-nested-module-sibling-call.md *)
let rec nested_qualified_fn_names (decls : Ast.decl list) : string list =
  List.concat_map (function
      | Ast.DMod (sub, _, sub_decls, _) ->
        let direct = List.filter_map (function
            | Ast.DFn (def, _) -> Some def.fn_name.txt
            | Ast.DLet (_, b, _) ->
              (match b.bind_pat with Ast.PatVar n -> Some n.txt | _ -> None)
            | _ -> None) sub_decls in
        List.map (fun n -> sub.txt ^ "." ^ n) (direct @ nested_qualified_fn_names sub_decls)
      | _ -> []) decls

(** Every bare fn name bound by the enclosing levels of [scopes] (see
    [rename_scoped_vars]), for [Lower_state.with_enclosing_module_fns]. *)
let scoped_names (scopes : (string * string list) list) : string list =
  List.filter (fun n -> not (String.contains n '.')) (List.concat_map snd scopes)

(** The span of a top-level declaration. *)
let decl_span (d : Ast.decl) : Ast.span =
  match d with
  | Ast.DFn (_, sp) | Ast.DLet (_, _, sp) | Ast.DType (_, _, _, _, sp)
  | Ast.DAlwaysLinearType (_, _, _, _, _, sp)
  | Ast.DActor (_, _, _, sp) | Ast.DProtocol (_, _, sp) | Ast.DMod (_, _, _, sp)
  | Ast.DSig (_, _, sp) | Ast.DInterface (_, sp) | Ast.DImpl (_, sp)
  | Ast.DExtern (_, sp) | Ast.DUse (_, sp) | Ast.DAlias (_, sp)
  | Ast.DNeeds (_, sp) | Ast.DProofCap (_, _, sp) | Ast.DTransitions (_, _, sp)
  | Ast.DApp (_, sp) | Ast.DDeriving (_, _, sp) | Ast.DSatisfy (_, _, sp)
  | Ast.DTest (_, sp) | Ast.DDescribe (_, _, sp) | Ast.DSetup (_, sp)
  | Ast.DSetupAll (_, sp) | Ast.DOpts (_, sp) -> sp

(** The bare names a module level defines as values: its fns and its
    variable-bound lets (the same set [lower_mod_decls] calls
    [direct_fn_names]). *)
let direct_def_names (decls : Ast.decl list) : string list =
  List.filter_map (function
      | Ast.DFn (def, _) -> Some def.fn_name.txt
      | Ast.DLet (_, b, _) ->
        (match b.bind_pat with Ast.PatVar n -> Some n.txt | _ -> None)
      | _ -> None) decls

(* ── Shadow uniquification (alpha-rename of shadowed local binders) ── *)

(** Make every local binder name within a function UNIQUE by alpha-renaming
    any binder that SHADOWS a name already in scope to a fresh name
    ([orig ^ "$sh" ^ N]).  References within the shadowed binder's scope are
    rewritten to match.

    Why this is necessary — the lowering CPS builds a block like
    [let x = 10 ; let x = x + 5 ; int_to_string(x)] into a right-nested chain
    of [ELet]s that reuse the SOURCE name verbatim:
        let x : Int = 10 in
        let x : Int = +(x, 5) in
        int_to_string(x)
    The tree is structurally correct (proper lexical nesting), and the native
    codegen ([llvm_emit]) copes because it renames colliding alloca slots.
    But every NAME-BASED TIR pass is vulnerable to capture: copy-propagation
    ([cprop]/[fold]) records [x -> 10] from the OUTER binding and substitutes
    it into [int_to_string(x)] — whose [x] semantically refers to the INNER
    binding — folding the program to [int_to_string(10)] (prints 10, not 15).
    The [--target js] backend independently emits nested [const x = (… x …)]
    blocks that hit the temporal-dead-zone (TDZ) on the self-reference.

    Making binder names unique at the end of lowering fixes the whole class at
    once (cprop, fold, inline, dce, and the JS [const] emitter) and aligns the
    compiled backends with the interpreter's lexical scoping.

    Minimal by design: a binder that does NOT shadow keeps its original name,
    so non-shadowing code (the overwhelming majority) is byte-for-byte
    unchanged and only genuinely-shadowing programs shift in TIR snapshots.

    [globals] maps names free in [fn] to the top-level names they mean.  A
    local binder of such a top-level name is renamed like a shadowing one, so
    it cannot capture the reference.  [free] is told every name that is
    neither local nor in [globals]. *)
let uniquify_fn ?(globals = []) ?(free = fun _ -> ()) (fn : Tir.fn_def) : Tir.fn_def =
  let module SMap = Map.Make (String) in
  let counter = ref 0 in
  let fresh (base : string) : string =
    incr counter; Printf.sprintf "%s$sh%d" base !counter in
  (* env maps a source name to the unique TIR name currently in scope. *)
  let resolve env name =
    match SMap.find_opt name env with Some n -> n | None -> free name; name in
  let rename_var env (v : Tir.var) : Tir.var = { v with Tir.v_name = resolve env v.Tir.v_name } in
  let rename_atom env = function
    | Tir.AVar v -> Tir.AVar (rename_var env v)
    | a -> a in
  (* Introduce a binder: if its name is already bound in [env] it shadows, so
     give it a fresh unique name; otherwise keep it.  Returns the (possibly
     renamed) var and the extended env for the binder's scope. *)
  let intro env (v : Tir.var) : Tir.var * 'a =
    if SMap.mem v.Tir.v_name env then
      let nn = fresh v.Tir.v_name in
      ({ v with Tir.v_name = nn }, SMap.add v.Tir.v_name nn env)
    else
      (v, SMap.add v.Tir.v_name v.Tir.v_name env) in
  let intro_all env (vs : Tir.var list) : Tir.var list * 'a =
    let env', vs' =
      List.fold_left (fun (env, acc) v ->
          let v', env' = intro env v in (env', v' :: acc)) (env, []) vs in
    (List.rev vs', env') in
  let rec go env = function
    | Tir.EAtom a        -> Tir.EAtom (rename_atom env a)
    | Tir.EApp (v, args) -> Tir.EApp (rename_var env v, List.map (rename_atom env) args)
    | Tir.ECallPtr (f, args) -> Tir.ECallPtr (rename_atom env f, List.map (rename_atom env) args)
    | Tir.ELet (v, e1, e2) ->
      (* e1 is in the OUTER scope; the binder is visible only in e2. *)
      let e1' = go env e1 in
      let v', env' = intro env v in
      Tir.ELet (v', e1', go env' e2)
    | Tir.ELetRec (fns, body) ->
      (* Function names are mutually visible in all bodies and the continuation. *)
      let env', fns_named =
        List.fold_left (fun (env, acc) (f : Tir.fn_def) ->
            if SMap.mem f.Tir.fn_name env then
              (* No [Provenance.rename]: a nested fn that can shadow is a
                 local named fn, and its span is not kept under its name
                 ([Provenance.local_span] reads `go$sh1` as `go`).  A rename
                 here moved the span of a TOP-LEVEL fn of that name. *)
              let nn = fresh f.Tir.fn_name in
              (SMap.add f.Tir.fn_name nn env, { f with Tir.fn_name = nn } :: acc)
            else
              (SMap.add f.Tir.fn_name f.Tir.fn_name env, f :: acc)) (env, []) fns in
      let fns' = List.map (go_fn env') (List.rev fns_named) in
      Tir.ELetRec (fns', go env' body)
    | Tir.ECase (scrut, branches, def) ->
      Tir.ECase (rename_atom env scrut,
                 List.map (fun (br : Tir.branch) ->
                     let vars', env' = intro_all env br.Tir.br_vars in
                     { br with Tir.br_vars = vars'; Tir.br_body = go env' br.Tir.br_body })
                   branches,
                 Option.map (go env) def)
    | Tir.ETuple atoms   -> Tir.ETuple (List.map (rename_atom env) atoms)
    | Tir.ERecord fields -> Tir.ERecord (List.map (fun (k, a) -> (k, rename_atom env a)) fields)
    | Tir.EField (a, f)  -> Tir.EField (rename_atom env a, f)
    | Tir.EUpdate (a, fields) ->
      Tir.EUpdate (rename_atom env a, List.map (fun (k, v) -> (k, rename_atom env v)) fields)
    | Tir.EAlloc (ty, args)      -> Tir.EAlloc (ty, List.map (rename_atom env) args)
    | Tir.EStackAlloc (ty, args) -> Tir.EStackAlloc (ty, List.map (rename_atom env) args)
    | Tir.EFree a        -> Tir.EFree (rename_atom env a)
    | Tir.EIncRC a       -> Tir.EIncRC (rename_atom env a)
    | Tir.EDecRC a       -> Tir.EDecRC (rename_atom env a)
    | Tir.EAtomicIncRC a -> Tir.EAtomicIncRC (rename_atom env a)
    | Tir.EAtomicDecRC a -> Tir.EAtomicDecRC (rename_atom env a)
    | Tir.EReuse (a, ty, args) -> Tir.EReuse (rename_atom env a, ty, List.map (rename_atom env) args)
    | Tir.EAllocHole (tok, ty, args, hole) ->
      Tir.EAllocHole (Option.map (rename_atom env) tok, ty,
                      List.map (rename_atom env) args, hole)
    | Tir.ESetField (o, i, v) ->
      Tir.ESetField (rename_atom env o, i, rename_atom env v)
    | Tir.ESeq (e1, e2)  -> Tir.ESeq (go env e1, go env e2)
  and go_fn env (f : Tir.fn_def) : Tir.fn_def =
    let params', env' = intro_all env f.Tir.fn_params in
    { f with Tir.fn_params = params'; Tir.fn_body = go env' f.Tir.fn_body } in
  go_fn (List.fold_left (fun env (name, target) ->
      SMap.add name target (SMap.add target target env)) SMap.empty globals) fn

(** [uniquify_fn], which also binds [fn]'s references to entry fns spelled
    `App.f` ([Lower_state._entry_prefix]) to the name the entry's `f` is
    defined under.  [defined]: is there a top-level fn or extern of this name?
    `App.f` itself is one when a module from another file is named like the
    entry and has an `f` (an entry `mod List` beside the stdlib's). *)
let bind_entry_refs ~(defined : string -> bool) (fn : Tir.fn_def) : Tir.fn_def =
  let prefix = !Lower_state._entry_prefix in
  if prefix = "" || not !Lower_state._entry_refs then uniquify_fn fn
  else begin
    let globals = ref [] in
    let free name =
      if String.starts_with ~prefix name && not (List.mem_assoc name !globals)
         && not (defined name) then begin
        let n = String.length prefix in
        let bare = String.sub name n (String.length name - n) in
        let target =
          Option.value ~default:bare
            (Hashtbl.find_opt !Lower_state._entry_builtin_shadows bare) in
        if defined target then globals := (name, target) :: !globals
      end in
    let plain = uniquify_fn ~free fn in
    if !globals = [] then plain else uniquify_fn ~globals:!globals fn
  end

(** A function-typed module-level [let] outside the entry module
    ([mod Cst do let inc = fn x -> x + 1 end]) is lowered to a zero-parameter
    fn [Cst.inc] that RETURNS the closure.  A reference to it is a reference to
    that closure value, so it must call the fn first:

    - a call [Cst.inc(4)] (lowered as the known call [EApp (Cst.inc, [4])],
      which passed 4 to the zero-arg fn) becomes
      [let t = Cst.inc() in call_ptr t(4)]; a zero-argument call of a
      [fn () -> ...] let ([Cst.thunk()]) likewise becomes
      [let t = Cst.thunk() in call_ptr t()];
    - a value use [let g = Cst.inc] / [List.map(xs, Cst.inc)] (an [AVar]
      atom, which both backends treat as the function itself at a [TFn] type:
      native wrapped the zero-arg fn in a closure trampoline, JS emitted its
      [$clo] wrapper) becomes [let t = Cst.inc() in ... t ...].

    [lets] maps the qualified fn name to the let's value type
    ([Lower_state._fn_typed_module_lets]).  A local binder of the same name
    shadows it.  Non-function lets need nothing: both backends already call a
    zero-arg fn read at a non-[TFn] type (#1170).
    specs/progress/2026-11-07-function-typed-module-let-outside-entry.md *)
let call_fn_typed_module_lets (lets : (string, Tir.ty) Hashtbl.t)
    (fn : Tir.fn_def) : Tir.fn_def =
  let module SSet = Set.Make (String) in
  let is_let bound name = Hashtbl.mem lets name && not (SSet.mem name bound) in
  (* The temporaries are numbered per fn, under a prefix of their own: this
     runs over every fn after lowering, outside any fn-body scope, and a name
     from the lowering counters would either repeat one of [fn]'s own or
     depend on how many lets the fns before it used. *)
  let n_calls = ref 0 in
  let call_var (v : Tir.var) : Tir.var * Tir.expr =
    let ty = Hashtbl.find lets v.Tir.v_name in
    incr n_calls;
    ({ Tir.v_name = Printf.sprintf "$mlet%d" !n_calls; v_ty = ty; v_lin = Tir.Unr },
     Tir.EApp ({ v with Tir.v_ty = Tir.TFn ([], ty) }, []))
  in
  let rec mentions bound (e : Tir.expr) =
    let atom = function Tir.AVar v -> is_let bound v.Tir.v_name | _ -> false in
    let atoms = List.exists atom in
    match e with
    | Tir.EAtom a | Tir.EField (a, _) | Tir.EFree a | Tir.EIncRC a | Tir.EDecRC a
    | Tir.EAtomicIncRC a | Tir.EAtomicDecRC a -> atom a
    | Tir.EApp (f, args) -> is_let bound f.Tir.v_name || atoms args
    | Tir.ECallPtr (a, args) | Tir.EReuse (a, _, args) -> atom a || atoms args
    | Tir.ELet (v, e1, e2) ->
      mentions bound e1 || mentions (SSet.add v.Tir.v_name bound) e2
    | Tir.ELetRec (fns, body) ->
      let bound = List.fold_left (fun s (f : Tir.fn_def) -> SSet.add f.Tir.fn_name s) bound fns in
      List.exists (fun (f : Tir.fn_def) ->
          mentions (List.fold_left (fun s (p : Tir.var) -> SSet.add p.Tir.v_name s)
                      bound f.Tir.fn_params) f.Tir.fn_body) fns
      || mentions bound body
    | Tir.ECase (a, brs, def) ->
      atom a
      || List.exists (fun (br : Tir.branch) ->
          mentions (List.fold_left (fun s (v : Tir.var) -> SSet.add v.Tir.v_name s)
                      bound br.Tir.br_vars) br.Tir.br_body) brs
      || (match def with Some d -> mentions bound d | None -> false)
    | Tir.ETuple args | Tir.EAlloc (_, args) | Tir.EStackAlloc (_, args) -> atoms args
    | Tir.ERecord fs -> List.exists (fun (_, a) -> atom a) fs
    | Tir.EUpdate (a, fs) -> atom a || List.exists (fun (_, a) -> atom a) fs
    | Tir.EAllocHole (tok, _, args, _) ->
      (match tok with Some a -> atom a | None -> false) || atoms args
    | Tir.ESetField (o, _, v) -> atom o || atom v
    | Tir.ESeq (e1, e2) -> mentions bound e1 || mentions bound e2
  in
  let rec go bound (e : Tir.expr) : Tir.expr =
    (* Each value use of a let gets its own call, bound just before [e]. *)
    let pre = ref [] in
    let atom a = match a with
      | Tir.AVar v when is_let bound v.Tir.v_name ->
        let t, call = call_var v in
        pre := (t, call) :: !pre;
        Tir.AVar t
      | a -> a in
    let atoms = List.map atom in
    let wrap e = List.fold_left (fun body (t, call) -> Tir.ELet (t, call, body)) e !pre in
    let bind_all bound vs = List.fold_left (fun s (v : Tir.var) -> SSet.add v.Tir.v_name s) bound vs in
    match e with
    (* Every [EApp] of a let here is a source call of its closure, including
       a zero-argument one ([let thunk = fn () -> 42]; [Cst.thunk()]):
       lowering itself never emits [EApp (let, [])] to read the value. *)
    | Tir.EApp (f, args) when is_let bound f.Tir.v_name ->
      let args = atoms args in
      let t, call = call_var f in
      wrap (Tir.ELet (t, call, Tir.ECallPtr (Tir.AVar t, args)))
    | Tir.EAtom a -> let a = atom a in wrap (Tir.EAtom a)
    | Tir.EApp (f, args) -> let args = atoms args in wrap (Tir.EApp (f, args))
    | Tir.ECallPtr (a, args) ->
      let a = atom a in let args = atoms args in wrap (Tir.ECallPtr (a, args))
    | Tir.ELet (v, e1, e2) ->
      Tir.ELet (v, go bound e1, go (SSet.add v.Tir.v_name bound) e2)
    | Tir.ELetRec (fns, body) ->
      let bound = List.fold_left (fun s (f : Tir.fn_def) -> SSet.add f.Tir.fn_name s) bound fns in
      Tir.ELetRec (List.map (fun (f : Tir.fn_def) ->
          { f with Tir.fn_body = go (bind_all bound f.Tir.fn_params) f.Tir.fn_body }) fns,
                   go bound body)
    | Tir.ECase (a, brs, def) ->
      let a = atom a in
      wrap (Tir.ECase (a, List.map (fun (br : Tir.branch) ->
          { br with Tir.br_body = go (bind_all bound br.Tir.br_vars) br.Tir.br_body }) brs,
                       Option.map (go bound) def))
    | Tir.ETuple args -> let args = atoms args in wrap (Tir.ETuple args)
    | Tir.ERecord fs -> let fs = List.map (fun (k, a) -> (k, atom a)) fs in wrap (Tir.ERecord fs)
    | Tir.EField (a, f) -> let a = atom a in wrap (Tir.EField (a, f))
    | Tir.EUpdate (a, fs) ->
      let a = atom a in
      let fs = List.map (fun (k, x) -> (k, atom x)) fs in
      wrap (Tir.EUpdate (a, fs))
    | Tir.EAlloc (ty, args) -> let args = atoms args in wrap (Tir.EAlloc (ty, args))
    | Tir.EStackAlloc (ty, args) -> let args = atoms args in wrap (Tir.EStackAlloc (ty, args))
    | Tir.ESeq (e1, e2) -> Tir.ESeq (go bound e1, go bound e2)
    (* RC / reuse / TRMC forms are inserted after lowering; never seen here. *)
    | Tir.EFree _ | Tir.EIncRC _ | Tir.EDecRC _ | Tir.EAtomicIncRC _
    | Tir.EAtomicDecRC _ | Tir.EReuse _ | Tir.EAllocHole _ | Tir.ESetField _ -> e
  in
  if Hashtbl.length lets = 0 then fn
  else
    let bound = List.fold_left (fun s (v : Tir.var) -> SSet.add v.Tir.v_name s)
        SSet.empty fn.Tir.fn_params in
    if mentions bound fn.Tir.fn_body
    then { fn with Tir.fn_body = go bound fn.Tir.fn_body }
    else fn

(* ── Declaration lowering ───────────────────────────────────────── *)

let the_clause (def : Ast.fn_def) : Ast.fn_clause =
  match def.fn_clauses with
  | [c] -> c
  | _ -> failwith (Printf.sprintf "TIR lower: fn %s has %d clauses (expected 1 after desugaring)"
                     def.fn_name.txt (List.length def.fn_clauses))

(* For polymorphic fn_defs, prefer the typechecker's inferred type over the
   surface annotation (see [lower_fn_def]). *)
let ty_from_tc_or_ann (tc_ty : Tir.ty) (ann : Ast.ty option) : Tir.ty =
  match tc_ty, ann with
  | Tir.TVar "_", Some t -> Lower_types.lower_ty t
  | Tir.TVar "_", None -> tc_ty
  | _ -> tc_ty

(** A fn's TIR parameters, as [lower_fn_def] gives them, without its body. *)
let fn_params (env : Lower_state.env) (def : Ast.fn_def) : Tir.var list =
  List.map (fun fp ->
      match fp with
      | Ast.FPNamed p ->
        let ty = ty_from_tc_or_ann (Lower_state.ty_of_span env p.Ast.param_name.span) p.param_ty in
        { Tir.v_name = p.param_name.txt;
          v_ty = ty;
          v_lin = Lower_types.lower_linearity p.param_lin }
      | Ast.FPPat (Ast.PatVar n) ->
        { Tir.v_name = n.txt; v_ty = Lower_state.ty_of_span env n.span; v_lin = Tir.Unr }
      | _ -> failwith "TIR lower: unexpected pattern param after desugaring"
    ) (the_clause def).fc_params

(** Lower a single function definition (post-desugaring: exactly 1 clause). *)
let lower_fn_def (env : Lower_state.env) (def : Ast.fn_def) : Tir.fn_def =
  let clause = the_clause def in
  (* For polymorphic fn_defs, prefer the typechecker's inferred type over the
     surface annotation.  The typechecker has already unified the source-level
     named type variable (e.g. `a` in `fn nth(xs: List(a), n: Int) : a`) with
     the unbound unification variable used in the body's typed expressions.
     Using `lower_ty` on the annotation would emit `TVar "a"`, but the body
     uses `TVar "_<id>"`.  Monomorphization's subst keys off the param TVar,
     so the two names must match — otherwise the body's TVars never get
     substituted and recursive calls fall back to a polymorphic specialization
     named e.g. `List.nth$List_V__1771$Int`, causing runtime infinite recursion.
     Only when the typechecker has no record for this span (placeholder
     [TVar "_"]) do we fall back to the source annotation. *)
  let params = fn_params env def in
  let ret_ty =
    (* Same rationale as params: prefer the typechecker's inferred return type,
       falling back to the source annotation only when the typechecker has no
       record for the body span. *)
    let tc_ret = Lower_state.ty_of_expr env clause.fc_body in
    ty_from_tc_or_ann tc_ret def.fn_ret_ty
  in
  (* Populate the parameter type scope so that body variable references can
     fall back to the declared parameter type when ty_of_span gives TError.
     Save/restore to handle nested lower_fn_def calls (impl methods, etc.). *)
  let saved_scope = Hashtbl.copy Lower_state._fn_param_types in
  Hashtbl.clear Lower_state._fn_param_types;
  List.iter (fun v -> Hashtbl.replace Lower_state._fn_param_types v.Tir.v_name v.Tir.v_ty) params;
  let body, locals =
    Lower_state.with_fn_body (fun () ->
        Lower_state.with_host
          (Lower_state.host_name ~mod_prefix:env.Lower_state.mod_prefix def.fn_name.txt)
          (fun () -> Lower_match.lower_expr env clause.fc_body)) in
  Hashtbl.clear Lower_state._fn_param_types;
  Hashtbl.iter (fun k v -> Hashtbl.replace Lower_state._fn_param_types k v) saved_scope;
  Provenance.note_span def.fn_name.txt def.fn_name.span;
  Provenance.attach_locals def.fn_name.txt locals;
  { fn_name = def.fn_name.txt; fn_params = params; fn_ret_ty = ret_ty; fn_body = body;
    fn_kind = Tir.FnNormal }  (* parsed user/stdlib/impl-method fn *)

(** Lower a type definition. *)
let lower_type_def (name : Ast.name) (_params : Ast.name list) (td : Ast.type_def) : Tir.type_def option =
  Provenance.note_type name.Ast.txt name.Ast.span;
  Hashtbl.replace Lower_types.type_params name.txt
    (List.map (fun (p : Ast.name) -> p.txt) _params);
  (match td with
   | Ast.TDRecord _ ->
     Hashtbl.replace Lower_types.record_type_params name.txt
       (List.map (fun (p : Ast.name) -> p.txt) _params)
   | _ -> ());
  match td with
  | Ast.TDVariant variants ->
    let ctors = List.map (fun (v : Ast.variant) ->
        (v.var_name.txt, List.map Lower_types.lower_ty v.var_args)
      ) variants in
    Some (Tir.TDVariant (name.txt, ctors))
  | Ast.TDRecord fields ->
    let fs = List.map (fun (f : Ast.field) ->
        (f.fld_name.txt, Lower_types.lower_ty f.fld_ty)
      ) fields in
    Some (Tir.TDRecord (name.txt, fs))
  | Ast.TDAlias _ -> None

(** Lower a single [DExtern] declaration's function list to [Tir.extern_decl]
    entries.  Factored out because lower.ml's [lower_module] previously had
    TWO verbatim-identical copies of this block (one in the top-level Pass 2
    walker, one in the nested [lower_mod_decls] walker) — verified
    byte-identical (module leading whitespace, which differed only because
    one copy sat one indentation level deeper inside a nested [match]) before
    deduping into this single shared helper. Both call sites now call this
    function and [@ externs :=] the result themselves. *)
let lower_extern_fns (edef : Ast.extern_def) (ext_fns : Ast.extern_fn list) : Tir.extern_decl list =
  List.map (fun (ef : Ast.extern_fn) ->
      let params = List.map (fun (_, t) -> Lower_types.lower_ty t) ef.ef_params in
      let ret = Lower_types.lower_ty ef.ef_ret_ty in
      (* A JS module specifier ("./x.mjs", "npm:...") isn't a C identifier;
         its externs still get a valid native symbol, so a module carrying a
         browser backend compiles natively as long as nothing native calls
         one (a call is then an undefined-symbol link error, not bad IR). *)
      let c_ident s = String.map (fun c ->
          match c with 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' -> c | _ -> '_') s in
      let c_name = match ef.ef_symbol with
        | Some s -> c_ident s
        | None   -> c_ident edef.Ast.ext_lib_name ^ "_" ^ ef.ef_name.txt in
      let js_sym = match ef.ef_symbol with
        | Some s -> s
        | None   -> ef.ef_name.txt in
      { Tir.ed_march_name = ef.ef_name.txt;
        ed_c_name = c_name;
        ed_lib_name = edef.Ast.ext_lib_name;
        ed_js_sym = js_sym;
        ed_params = params;
        ed_consumed = ef.ef_param_consumed;
        ed_blocking = ef.ef_blocking;
        ed_raises = ef.ef_raises;
        ed_ret = ret }
    ) ext_fns

(* ── Qualified module lowering (implementation) ───────────────── *)

(** Lower all declarations from a stdlib module's body, adding functions
    and types to the current module-level accumulator refs. *)
let rec lower_stdlib_mod_decls ?(enclosing = []) (env : Lower_state.env) prefix decls =
  let direct_fn_names = List.filter_map (function
      | Ast.DFn (def, _) -> Some def.fn_name.txt
      | Ast.DLet (_, b, _) ->
        (match b.bind_pat with Ast.PatVar n -> Some n.txt | _ -> None)
      | _ -> None) decls in
  (* [enclosing]: the lexically enclosing modules' levels, innermost-first —
     see [rename_scoped_vars].  Each level also carries its submodules' fns
     by relative name ([nested_qualified_fn_names]); [scoped_names] still
     sees only bare names, since the qualified ones never name a local. *)
  let scopes = (prefix, direct_fn_names @ nested_qualified_fn_names decls) :: enclosing in
  Lower_state.with_current_module_fns direct_fn_names (fun () ->
  Lower_state.with_enclosing_module_fns (scoped_names enclosing) (fun () ->
  List.iter (fun d ->
      match d with
      | Ast.DFn (def, _) ->
        let fn = lower_fn_def env def in
        let fn = rename_scoped_vars scopes fn in
        Provenance.rename ~old:fn.fn_name ~new_:(prefix ^ fn.fn_name);
        Lower_state.note_fn_needs ~final:(prefix ^ fn.fn_name)
          ~display:(prefix ^ def.fn_name.txt) def;
        Lower_state.note_fn_grant ~final:(prefix ^ fn.fn_name)
          ~key:(Some (prefix ^ def.fn_name.txt)) ~file:def.fn_name.span.file;
        if Hot_reload.work_entry_source def.fn_name.txt def.fn_name.span.file then
          Hot_reload.note_work_entry (prefix ^ fn.fn_name);
        !Lower_state._fns_ref := { fn with fn_name = prefix ^ fn.fn_name } :: !(!Lower_state._fns_ref)
      | Ast.DType (_, tname, params, td, _)
      | Ast.DAlwaysLinearType (_, _, tname, params, td, _) ->
        let qtname = { tname with txt = prefix ^ tname.txt } in
        (match lower_type_def qtname params td with
         | Some td' -> !Lower_state._types_ref := td' :: !(!Lower_state._types_ref)
         | None -> ())
      | Ast.DMod (sub_name, _, sub_decls, _) ->
        lower_stdlib_mod_decls ~enclosing:scopes env (prefix ^ sub_name.txt ^ ".") sub_decls
      | Ast.DLet (_, b, let_sp) ->
        (* Module-level let bindings are compiled as zero-arg functions so they
           can be referenced by qualified name (e.g. Crypto.pw_dklen). *)
        (match b.bind_pat with
         | Ast.PatVar n ->
           let rhs, locals =
             Lower_state.with_fn_body (fun () -> Lower_match.lower_expr env b.bind_expr) in
           Provenance.attach_locals (prefix ^ n.txt) locals;
           let fn : Tir.fn_def = {
             fn_name   = prefix ^ n.txt;
             fn_params = [];
             fn_ret_ty = (match b.bind_ty with Some t -> Lower_types.lower_ty t
                          | None -> Lower_state.ty_of_expr env b.bind_expr);
             fn_body   = rhs;
             fn_kind   = Tir.FnNormal;  (* module-level `let` as zero-arg fn *)
           } in
           (* Qualify its bare references to this module's (and enclosing
              modules') fns, as a DFn's are: `let own = own_check` in a
              library module otherwise named an undefined `@own_check`. *)
           let fn = rename_scoped_vars scopes fn in
           Lower_state.note_module_let fn;
           Lower_state.note_fn_grant ~final:fn.fn_name ~key:(Some fn.fn_name)
             ~file:let_sp.Ast.file;
           !Lower_state._fns_ref := fn :: !(!Lower_state._fns_ref)
         | _ -> ())
      | _ -> ()
    ) decls))

let () = Lower_state._ensure_module_lowered := (fun env mod_name ->
  if not (Hashtbl.mem !Lower_state._lowered_modules mod_name) then begin
    Hashtbl.replace !Lower_state._lowered_modules mod_name ();
    match March_modules.Module_registry.find_stdlib_file mod_name with
    | None -> ()
    | Some path ->
      !Lower_state.lazy_module_load_hook mod_name;
      (try
         let ic = open_in_bin path in
         let n = in_channel_length ic in
         let b = Bytes.create n in
         really_input ic b 0 n;
         close_in ic;
         let src = Bytes.to_string b in
         let lexbuf = Lexing.from_string src in
         lexbuf.Lexing.lex_curr_p <-
           { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
         let ast = March_parser.Parse.module_of_lexbuf lexbuf in
         let ast = March_desugar.Desugar.desugar_module ast in
         (* Lemma erasure (reflection design §4.5), as the driver runs it over
            the stdlib it merges: a module loaded here must not lower its
            `@[lemma]` bodies either.  Those bodies call the module's
            polymorphic helpers at an unconstrained type variable
            (`reverse_onto(xs, Nil)`), which then survives monomorphisation. *)
         let reserved =
           March_desugar.Lemma_erase.reserved_by
             (List.map fst March_typecheck.Typecheck_builtins.builtin_bindings
              @ List.map fst March_typecheck.Typecheck_builtins.builtin_interface_bindings)
         in
         let decls = March_desugar.Lemma_erase.erase_module ~reserved ast.mod_decls in
         (* Mirror the driver's second erasure pass for ghost helpers and arguments. *)
         let decls = March_desugar.Ghost.erase ~reserved ~top:mod_name ~whole:ast.mod_decls decls in
         (* Lazily lowered from inside whatever body referenced it, possibly
            an entry fn's: a stdlib module's bare builtin name is the
            builtin, never the entry's same-named fn. *)
         (* Nor does it see that body's imports. *)
         let env = { env with Lower_state.current_module_aliases = Hashtbl.create 1 } in
         let in_entry = !Lower_state._in_entry_file in
         Lower_state._in_entry_file := false;
         Fun.protect ~finally:(fun () -> Lower_state._in_entry_file := in_entry) (fun () ->
         Lower_state.with_builtin_shadows (Hashtbl.create 0) (fun () ->
             lower_stdlib_mod_decls env (mod_name ^ ".") decls))
       with _ -> ())
  end)
