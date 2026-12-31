(** The CPS/ANF lowering core — [lower_to_atom_k], [lower_expr], [lower_atoms_k].

    One [let rec … and] group: the mutually-recursive heart of AST → TIR
    lowering that every other [Lower_*] module calls into.  Moved VERBATIM out
    of [Lower] (finding 3 of
    [specs/2026-08-25-file-decomposition-analysis.md]); [Lower] re-exports the
    three names, so no call site changed.

    ── Why the [Lower_match] hook lives at the BOTTOM of this file ──────────

    [Lower_match] is mutually recursive with [lower_expr] (2 call directions,
    5 edges) and the cycle is broken by a forward ref, installed once at
    module-load time by the [let () = Lower_match.install_lower_expr] at the
    end of this file.  That hook MOVED WITH THE BAND and must stay here: it
    has to run after [lower_expr] is defined, and it cannot live in [Lower]
    any more, because [Lower] no longer defines [lower_expr] — it only
    aliases it.  Leaving the hook behind builds, but installs the alias
    before/independently of this module's initialisation, which is exactly
    the kind of init-order bug an oracle cannot see.

    The alias block below is a verbatim copy of the one in [lower.ml]: 16
    one-line re-exports of [Lower_state] / [Lower_types] / [Lower_decls]
    values the band uses.  No logic is duplicated. *)

module Ast = March_ast.Ast
module Typecheck = March_typecheck.Typecheck

type env = Lower_state.env = {
  type_map : (Ast.span, Typecheck.ty) Hashtbl.t option;
  current_module_aliases : (string, string) Hashtbl.t;
  mod_prefix : string;
  collision_set : (string, string list) Hashtbl.t;
}

let ty_of_span = Lower_state.ty_of_span
let ty_of_expr = Lower_state.ty_of_expr

(** Does the lowered statement [e] throw away a value it owns that Perceus
    cannot release where it stands?  A statement whose every path ends in a
    call is typed and released by [Perceus_core.discarded_call_result_ty].  One
    that builds a cell ([[x]], [Some(f())]), or whose arms mix a call or a new
    cell with a variable, a literal or a field read, is not: the cell's type
    arguments are gone by then, and the borrowed arms need a dup.  Bound to a
    [let] it gets both, as [let _ = e] does. *)
let drops_fresh_value (e : Tir.expr) : bool =
  let calls = ref false and cells = ref false and others = ref false in
  let rec tails = function
    | Tir.ELet (_, _, b) | Tir.ESeq (_, b) | Tir.ELetRec (_, b) -> tails b
    | Tir.ECase (_, brs, def) ->
      List.iter (fun (br : Tir.branch) -> tails br.Tir.br_body) brs;
      Option.iter tails def
    | Tir.EApp _ | Tir.ECallPtr _ -> calls := true
    | Tir.ETuple [] -> others := true   (* Unit *)
    | Tir.EAlloc _ | Tir.ETuple _ | Tir.ERecord _ | Tir.EUpdate _ -> cells := true
    | _ -> others := true
  in
  tails e;
  !cells || (!calls && !others)

(** [e] can be evaluated ahead of time without any observable difference:
    it cannot fail, loop or have an effect.  Used to keep `a && e` /
    `a || e` as the strict builtin (one `and`/`or`) instead of a branch.
    Comparisons and `+ - *` count only on Int/Float/Bool operands, whose
    builtins are total (Int arithmetic wraps); on any other type `==` may
    run a user `Eq` impl.  `/` and `%` can trap, so they count only with a
    non-zero integer-literal divisor; no call ever counts. *)
let rec eager_safe env (e : Ast.expr) : bool =
  let scalar x = match ty_of_expr env x with
    | Tir.TInt | Tir.TFloat | Tir.TBool -> true
    | _ -> false in
  match e with
  | Ast.EVar _ | Ast.ELit _ -> true
  | Ast.EApp (Ast.EVar { txt = ("<" | "<=" | ">" | ">=" | "==" | "!="
                               | "+" | "-" | "*" | "&&" | "||"); _ }, [x; y], _) ->
    scalar x && scalar y && eager_safe env x && eager_safe env y
  | Ast.EApp (Ast.EVar { txt = ("/" | "%"); _ }, [x; Ast.ELit (Ast.LitInt k, _)], _)
    when k <> 0 ->
    scalar x && eager_safe env x
  | Ast.EApp (Ast.EVar { txt = ("not" | "!" | "negate"); _ }, [x], _) ->
    scalar x && eager_safe env x
  | _ -> false

let unknown_ty = Lower_types.unknown_ty
let lower_ty = Lower_types.lower_ty
let lower_linearity = Lower_types.lower_linearity
let fresh_name = Lower_state.fresh_name
let fresh_var = Lower_state.fresh_var
let _fn_param_types = Lower_state._fn_param_types
let _use_aliases = Lower_state._use_aliases
let _protocol_roles = Lower_state._protocol_roles
let _current_module_fns = Lower_state._current_module_fns

(* The panic/todo/unreachable call whose site the panic-site arm of
   [lower_expr] is lowering, so the same call is not matched twice. *)
let panic_site_lowering : Ast.expr option ref = ref None

(** The value-level supervisor DSL (`app … Supervisor.spec(:one_for_one,
    [worker(W)])`) is interpreter-only: these names typecheck, [eval.ml]
    implements them, and the compiled backend has neither a lowering nor a C
    symbol, so a compiled program used to die at LINK time with
    `Undefined symbols: _worker` -- a C symbol with no March span. Rejecting
    the call here turns that into a positioned compile-time error. A user
    function of the same name shadows the builtin (the typechecker already
    resolved it that way), so [_current_module_fns] is consulted first.
    specs/2026-09-11-correctness-fixes-design.md §3.

    Each entry carries the sentence the diagnostic uses after "`<name>` ...",
    so the reason is specific to the builtin. The dynamic-supervisor queries,
    [App.stop] and [task_spawn_link] joined on 2026-09-24
    (specs/progress/2026-09-24-interpreter-only-builtins.md): each acts on
    interpreter-only state (the dynamic-supervisor registry, the `app`
    declaration's shutdown flag, the eager task/actor link) that has no
    compiled counterpart to lower onto. *)
let supervisor_spec_reason =
  "builds a value-level supervisor spec, which only the interpreter runs; a \
   compiled program declares its children in a `supervise do ... end` block \
   inside the supervising actor (see docs/supervision.md). The `app` / \
   `Supervisor.spec` DSL is interpreter-only."

let dynamic_supervisor_reason =
  "queries a dynamic supervisor created by `dynamic_supervisor(...)`, which \
   only the interpreter runs, so a compiled program has no such supervisor to \
   ask. A compiled program supervises its children in a `supervise do ... end` \
   block inside the supervising actor (see docs/supervision.md)."

let interpreter_only_builtin_reasons : (string * string) list = [
  ("worker", supervisor_spec_reason);
  ("dynamic_supervisor", supervisor_spec_reason);
  ("Supervisor.spec", supervisor_spec_reason);
  ("Supervisor.start_child", supervisor_spec_reason);
  ("Supervisor.stop_child", dynamic_supervisor_reason);
  ("Supervisor.which_children", dynamic_supervisor_reason);
  ("Supervisor.count_children", dynamic_supervisor_reason);
  ("App.stop",
   "stops the supervision tree of an `app` declaration, which only the \
    interpreter runs (a compiled program ignores `app`). A compiled program \
    ends when `main` returns, or exits early with `Process.exit(code)`.");
  ("task_spawn_link",
   "links a task to an actor so the task fails if the actor dies, which only \
    the interpreter implements; the compiled task runtime has no task/actor \
    link. Use `Task.async` and watch the actor with `monitor` or `is_alive`.");
]

let interpreter_only_builtins = List.map fst interpreter_only_builtin_reasons
let resolve_use_alias = Lower_state.resolve_use_alias
let _ensure_module_lowered = Lower_state._ensure_module_lowered
let _default_dispatch = Lower_state._default_dispatch
let resolve_iface_method = Lower_state.resolve_iface_method
let lower_fn_def = Lower_decls.lower_fn_def

(* ── Poly let-bound values: type the binding at its use site (#1173) ─── *)

(** A let binder's type is tracked in [Lower_state._poly_let_uses] when it
    still holds a real type variable.  Function-typed binders are left out:
    a generalized lambda is specialised by [Mono] through its call sites, a
    separate mechanism this must not second-guess. *)
let poly_let_candidate (t : Tir.ty) : bool =
  let rec has_fn = function
    | Tir.TFn _ -> true
    | Tir.TTuple ts | Tir.TCon (_, ts) -> List.exists has_fn ts
    | Tir.TRecord fs -> List.exists (fun (_, t) -> has_fn t) fs
    | Tir.TPtr t -> has_fn t
    | _ -> false
  in
  Mono.has_tvar t && not (has_fn t)

(** True when [e] BUILDS its value in a representation its static type
    decides: constructors, record and tuple literals, literals, over leaves
    that are literals, variables whose type holds no type variable, or another
    tracked poly let binding (a `let y = x` chain).  Only such a binding may
    be retyped at its use site.  A call is never one: a builtin that returns
    a type variable hands back a value whose layout the RUNTIME fixed
    (`record_from_list` builds a dynamic record the update lowering must keep
    treating as erased), and a generic fn is specialised by [Mono] from its
    arguments, not from here. *)
let rec poly_let_rhs_ok (env : env) (e : Ast.expr) : bool =
  match e with
  | Ast.ELit _ -> true
  | Ast.ECon (_, args, _) | Ast.ETuple (args, _) -> List.for_all (poly_let_rhs_ok env) args
  | Ast.ERecord (fields, _) -> List.for_all (fun (_, fe) -> poly_let_rhs_ok env fe) fields
  | Ast.EAnnot (inner, _, _) -> poly_let_rhs_ok env inner
  | Ast.EVar { txt; span; _ } ->
    Hashtbl.mem Lower_state._poly_let_uses txt
    || (match Hashtbl.find_opt _fn_param_types txt with
        | Some t -> not (Mono.has_tvar t)
        | None -> not (Mono.has_tvar (ty_of_span env span)))
  | _ -> false

(** The substitution that specialises an unannotated poly let binding
    (binder type [bty], [_fn_param_types] type [installed]) to the single type
    every recorded use instantiates it at, or [None] to leave it as it is.

    [None] when the uses disagree (the binding is used at two types, which
    one value cannot serve), when a use's type is the lowering's unknown
    placeholder, when no type variable actually moves, or when the
    substituted binder type is not exactly the use type (the use is not an
    instance of the binding, e.g. a stale type_map entry).  Every [None]
    keeps the lowering as it was before #1173. *)
let poly_let_specialisation (bty : Tir.ty) (installed : Tir.ty)
    (uses : Tir.ty list) : (Mono.ty_subst * Tir.ty) option =
  let rec has_placeholder = function
    | Tir.TVar "_" -> true
    | Tir.TTuple ts | Tir.TCon (_, ts) -> List.exists has_placeholder ts
    | Tir.TRecord fs -> List.exists (fun (_, t) -> has_placeholder t) fs
    | Tir.TFn (ps, r) -> List.exists has_placeholder (r :: ps)
    | Tir.TPtr t -> has_placeholder t
    | _ -> false
  in
  match List.sort_uniq compare uses with
  | [use_ty] when not (has_placeholder use_ty) ->
    let s = Mono.match_ty installed use_ty (Mono.match_ty bty use_ty []) in
    let s = List.filter (fun (n, t) -> t <> Tir.TVar n) s in
    if s <> [] && Mono.subst_ty s bty = use_ty then Some (s, use_ty) else None
  | _ -> None

(** Give every occurrence of the variable [name] in [body] the type [ty],
    stopping where an inner binder ([ELet], a fn name or parameter, a case
    branch variable) shadows [name].  Used to retype the uses of a poly let
    binding after [poly_let_specialisation] concretized the binder. *)
let retype_var_uses (name : string) (ty : Tir.ty) (body : Tir.expr) : Tir.expr =
  let rv (v : Tir.var) =
    if String.equal v.Tir.v_name name then { v with Tir.v_ty = ty } else v in
  let ra = function Tir.AVar v -> Tir.AVar (rv v) | a -> a in
  let ral = List.map ra in
  let rfs = List.map (fun (n, a) -> (n, ra a)) in
  let rec go = function
    | Tir.EAtom a -> Tir.EAtom (ra a)
    | Tir.EApp (f, args) -> Tir.EApp (rv f, ral args)
    | Tir.ECallPtr (f, args) -> Tir.ECallPtr (ra f, ral args)
    | Tir.ELet (v, e1, e2) ->
      Tir.ELet (v, go e1, if String.equal v.Tir.v_name name then e2 else go e2)
    | Tir.ELetRec (fns, cont) as e ->
      if List.exists (fun fn -> String.equal fn.Tir.fn_name name) fns then e
      else
        let fns' = List.map (fun fn ->
            if List.exists (fun p -> String.equal p.Tir.v_name name) fn.Tir.fn_params
            then fn
            else { fn with Tir.fn_body = go fn.Tir.fn_body }) fns in
        Tir.ELetRec (fns', go cont)
    | Tir.ECase (a, brs, def) ->
      Tir.ECase (ra a,
                 List.map (fun br ->
                     if List.exists (fun v -> String.equal v.Tir.v_name name) br.Tir.br_vars
                     then br
                     else { br with Tir.br_body = go br.Tir.br_body }) brs,
                 Option.map go def)
    | Tir.ETuple atoms -> Tir.ETuple (ral atoms)
    | Tir.ERecord fs -> Tir.ERecord (rfs fs)
    | Tir.EField (a, n) -> Tir.EField (ra a, n)
    | Tir.EUpdate (a, fs) -> Tir.EUpdate (ra a, rfs fs)
    | Tir.EAlloc (t, args) -> Tir.EAlloc (t, ral args)
    | Tir.EStackAlloc (t, args) -> Tir.EStackAlloc (t, ral args)
    | Tir.EFree a -> Tir.EFree (ra a)
    | Tir.EIncRC a -> Tir.EIncRC (ra a)
    | Tir.EDecRC a -> Tir.EDecRC (ra a)
    | Tir.EAtomicIncRC a -> Tir.EAtomicIncRC (ra a)
    | Tir.EAtomicDecRC a -> Tir.EAtomicDecRC (ra a)
    | Tir.EReuse (a, t, args) -> Tir.EReuse (ra a, t, ral args)
    | Tir.EAllocHole (tok, t, args, hole) ->
      Tir.EAllocHole (Option.map ra tok, t, ral args, hole)
    | Tir.ESetField (o, i, v) -> Tir.ESetField (ra o, i, ra v)
    | Tir.ESeq (e1, e2) -> Tir.ESeq (go e1, go e2)
  in
  go body

(* ── Scope values and restrict (ocap phase 5) ── *)

let scope_ty : Tir.ty = Tir.TCon ("Scope", [])
let string_list_ty : Tir.ty = Tir.TCon ("List", [ Tir.TString ])

let is_scope_ty (t : Tir.ty) : bool =
  match t with Tir.TCon ("Scope", []) -> true | _ -> false

(** A call of the stdlib fn [name] ([Mod.fn]), its module lowered (it may be
    one nothing else in the program names). *)
let stdlib_call (env : env) (name : string) (arg_tys : Tir.ty list) (ret : Tir.ty)
    (args : Tir.atom list) : Tir.expr =
  (match String.index_opt name '.' with
   | Some i -> !_ensure_module_lowered env (String.sub name 0 i)
   | None -> ());
  Tir.EApp ({ Tir.v_name = name; v_ty = Tir.TFn (arg_tys, ret); v_lin = Tir.Unr }, args)

(** [k] applied to a [List(String)] of [atoms], in order. *)
let string_list (atoms : Tir.atom list) (k : Tir.atom -> Tir.expr) : Tir.expr =
  let nil = fresh_var string_list_ty in
  let rec cons acc = function
    | [] -> k (Tir.AVar acc)
    | a :: rest ->
      let v = fresh_var string_list_ty in
      Tir.ELet (v, Tir.EAlloc (Tir.TCon ("List.Cons", []), [ a; Tir.AVar acc ]), cons v rest)
  in
  Tir.ELet (nil, Tir.EAlloc (Tir.TCon ("List.Nil", [ Tir.TString ]), []), cons nil (List.rev atoms))

(** A scope option in the classifier's encoding ([methods=get,post],
    [prefix=w.], [no_redirects]) as the source text [Scope.build] joins into
    the entry ([methods(get, post)], [prefix("w.")], [no_redirects]): the
    printing [Cap_request.scoped_text] does for a [needs] entry. *)
let option_source (o : string) : string =
  match String.index_opt o '=' with
  | None -> o
  | Some i ->
    let k = String.sub o 0 i and v = String.sub o (i + 1) (String.length o - i - 1) in
    if k = "methods" then Printf.sprintf "%s(%s)" k (String.concat ", " (String.split_on_char ',' v))
    else Printf.sprintf "%s(%s)" k (March_ast.Cap_request.quote v)

(** The canonical text of literal scope entries; [()] for none. *)
let literal_scope_text (entries : March_caps.Scope_expr.entry list) : string * bool =
  match March_ast.Cap_request.request_of_entries entries with
  | "", scoped -> ("()", scoped)
  | t, scoped -> (t, scoped)

(* ── CPS-based ANF lowering ────────────────────────────────────── *)

(** Lower an expression, ensuring the result is an atom.
    [k] is called with the resulting atom, and any necessary [ELet]
    bindings are wrapped around the result of [k].

    This is the core ANF trick: non-atomic expressions get a fresh
    variable name, their lowered form becomes the RHS of an [ELet],
    and the continuation [k] receives the bound variable as an atom. *)

(* The part list of a ~H template, as Desugar.html_interp_to_iolist builds it:
   a literal cons list of [IOList.from_string(<literal>)] (code -1),
   [html_hole(<id>, e)] (code id) and [IOList.from_string(e)] for an injected
   fragment (code -2).  [None] for any other shape, which then lowers as the
   ordinary call it also is. *)
let rec html_template_parts (e : Ast.expr) : (int * Ast.expr) list option =
  match e with
  | Ast.ECon ({ txt = "Nil"; _ }, [], _) -> Some []
  | Ast.ECon ({ txt = "Cons"; _ }, [hd; tl], _) ->
    (match html_template_part hd, html_template_parts tl with
     | Some p, Some rest -> Some (p :: rest)
     | _ -> None)
  | _ -> None
and html_template_part (e : Ast.expr) : (int * Ast.expr) option =
  match e with
  | Ast.EApp (Ast.EVar { txt = "IOList.from_string"; _ },
              [ (Ast.ELit (Ast.LitString _, _) as l) ], _) -> Some (-1, l)
  | Ast.EApp (Ast.EVar { txt = "html_hole"; _ },
              [ Ast.ELit (Ast.LitInt id, _); v ], _) when id >= 0 -> Some (id, v)
  | Ast.EApp (Ast.EVar { txt = "IOList.from_string"; _ }, [ frag ], _) -> Some (-2, frag)
  | _ -> None

let rec lower_to_atom_k (env : env) (e : Ast.expr) (k : Tir.atom -> Tir.expr) : Tir.expr =
  match e with
  | Ast.ELit (lit, _) -> k (Tir.ALit lit)
  (* A first-class `tap` (passed, not applied): every applied `tap(x)` is
     rewritten to `x` in [lower_expr] before its head is lowered here, so this
     can only be a value reference, which has no compiled symbol to point at. *)
  | Ast.EVar { txt = "tap"; span; _ }
    when not (Hashtbl.mem !_current_module_fns "tap")
         && not (Hashtbl.mem _fn_param_types "tap") ->
    raise (March_errors.Errors.Diagnostic_exn
             (March_errors.Errors.make ~code:March_errors.Errors.Code.compiled_unsupported ~span
                "`tap` can only be called directly in a compiled program, not \
                 passed as a value; write `fn x -> tap(x)` instead."))
  | Ast.EVar { txt = name; span; _ } ->
    let name = resolve_use_alias env name in
    (match String.index_opt name '.' with
     | Some i -> !_ensure_module_lowered env (String.sub name 0 i)
     | None -> ());
    let ty = ty_of_span env span in
    Lower_state.note_poly_let_use name ty;
    (* Use the parameter's declared type (from _fn_param_types) when available,
       rather than ty_of_span.  The type_map is shared across the whole program
       and ty_of_span may return a stale or spurious type for a parameter
       use-site (e.g. Result(String,String) instead of the concrete storage
       record type, because the mutable typechecker TVar was linked elsewhere).
       _fn_param_types is kept accurate for the current scope by lower_fn_def
       (which sets it to the function's declared params, saved/restored on
       nesting) and the ELam case (which installs the lambda's own params and
       removes enclosing-function entries that the lambda shadows). *)
    let ty = match Hashtbl.find_opt _fn_param_types name with
      | Some param_ty -> param_ty
      | None -> ty
    in
    k (Tir.AVar { v_name = name; v_ty = ty; v_lin = Tir.Unr })
  | Ast.ETuple (es, _) ->
    (* Bind a tuple to a fresh var typed from its ELEMENTS when the tuple's
       own span does not record a tuple type.  Desugar synthesises the
       multi-arg-fn match scrutinee as an [ETuple] sharing the function/match
       span (fn_span); [ty_of_expr] on that tuple therefore returns the MATCH
       RESULT type (the fn's return type), not the tuple type — which then
       reaches codegen as a non-pointer scrutinee destructured as $TupleN and
       ICEs ("constructor pattern $TupleN(...) destructures a non-pointer
       scrutinee").  Each [__argN] element has its own correctly-typed
       synthetic span, so deriving [TTuple] from the per-element types sidesteps
       the collision.  A tuple whose own span correctly records a [TTuple] keeps
       that precise type unchanged. *)
    lower_atoms_k env es (fun atoms ->
      let ty = match ty_of_expr env e with
        | Tir.TTuple _ as t -> t
        | _ -> Tir.TTuple (List.map (ty_of_expr env) es)
      in
      let v = fresh_var ty in
      Tir.ELet (v, Tir.ETuple atoms, k (Tir.AVar v)))
  | _ ->
    let rhs = lower_expr env e in
    (match rhs with
     (* Already a VARIABLE atom — pass it straight through instead of binding
        it to a fresh temp.  `let v = EAtom (AVar x) in k (AVar v)` and
        `k (AVar x)` are equivalent in ANF, but they are NOT equivalent to
        Perceus: the let-bound alias looks like a second owned reference to the
        same value, so RC insertion brackets it with an inc_rc/dec_rc pair that
        buys nothing.  This arm is reached when a lowering rule collapses an
        expression to one of its operands — e.g. the `Show$String.show`
        identity elision above, which every `"${s}"` interpolation of a String
        goes through.

        Restricted to [AVar] on purpose.  A LITERAL atom carries no type of its
        own, so the fresh binder's [ty_of_expr] ascription is load-bearing for
        it: passing a bare `ALit (LitAtom …)` through drops that type and
        `println(:x)` / `show(:x)` fall back to the untyped path and print `()`
        instead of `:x`. *)
     | Tir.EAtom (Tir.AVar _ as a) -> k a
     | _ ->
       (* Prefer the type the LOWERING computed over the one the source span
          records.  For a lambda, [lower_expr] returns
          [ELetRec ([fn], EAtom (AVar fn_var))] and builds [fn_var.v_ty] as
          [TFn (param_tys, ret_ty)] from the fn_def it just constructed — that
          is authoritative by construction.  [ty_of_expr env e] consults the
          shared type_map by span, which for a ZERO-ARG lambda hands back the
          RETURN type instead of `() -> ret`, so the temp holding the closure
          is typed as whatever the thunk computes.  Codegen then loads the
          captured closure with the return type's LLVM representation:
          `Task.async(fn () -> 1.5)` typed the captured `f : () -> Float` as
          `Float`, emitted `load double` for a closure pointer and
          `inttoptr i64 %d` on a `double`, and clang rejected the module
          ('%ldN' defined with type 'double' but expected 'i64').  An Int thunk
          is mistyped identically and merely survives because i64 and ptr share
          a register — so this is a latent miscompile for every zero-arg
          lambda, not only the Float one that made it visible.
          See specs/progress/2026-08-21-float-returning-task-compiled.md. *)
       let ty = match rhs with
         | Tir.ELetRec ([_], Tir.EAtom (Tir.AVar fv)) -> fv.Tir.v_ty
         | _ -> ty_of_expr env e
       in
       let v = fresh_var ty in
       Tir.ELet (v, rhs, k (Tir.AVar v)))

(** Lower a list of expressions to atoms using CPS. *)
and lower_atoms_k (env : env) (es : Ast.expr list) (k : Tir.atom list -> Tir.expr) : Tir.expr =
  match es with
  | [] -> k []
  | e :: rest ->
    lower_to_atom_k env e (fun a ->
      lower_atoms_k env rest (fun rest_atoms ->
        k (a :: rest_atoms)))

(** A scope expression ([March_caps.Scope_expr.classify] is [Literal] or
    [Computed]) as the [Scope] value it stands for. *)
and lower_scope_expr (env : env) (e : Ast.expr) : Tir.expr =
  match March_caps.Scope_expr.classify e with
  | March_caps.Scope_expr.Literal entries ->
    let text, _ = literal_scope_text entries in
    stdlib_call env "Scope.literal" [ Tir.TString ] scope_ty [ Tir.ALit (Ast.LitString text) ]
  | March_caps.Scope_expr.Computed { kind; strings; options } ->
    lower_atoms_k env strings (fun satoms ->
        string_list satoms (fun strings_atom ->
            string_list
              (List.map (fun o -> Tir.ALit (Ast.LitString (option_source o))) options)
              (fun options_atom ->
                 stdlib_call env "Scope.build"
                   [ Tir.TString; string_list_ty; string_list_ty ]
                   (Tir.TCon ("Result", [ scope_ty; Tir.TCon ("ScopeError", []) ]))
                   [ Tir.ALit (Ast.LitString kind); strings_atom; options_atom ])))
  | March_caps.Scope_expr.Not_scope ->
    (* The type checker reports a malformed scope expression
       ([invalid_cap_scope]), so none reaches lowering. *)
    failwith "internal compiler error: a capability path in expression position \
              is not a scope expression"

(** [restrict es do body end] (the whole is [e], spanning from the
    [restrict] keyword at [sp]) as a [ByRestrict(where)] frame around
    [body], where [where] is [<source basename>:<line>] of the keyword (the
    type checker's spelling):

    {v
      let l = <layer> in let s = Authority.enter_fn(l) in
      let r = <body> in cap_restore(s); r
    v}

    A literal restrict's layer is the new top-level fn
    [<encl>$restrict<N>$auth_layer() = Authority.restrict_layer(where, text)],
    built once per site like a function frame's ([Tir_names.is_auth_layer_fn]);
    a computed one's is [Authority.restrict_layer(where, Scope.text(<union of
    the entries>))], parsed at each entry.  Every site is recorded in
    [Lower_state.restrict_sites]; [Auth_rt.restricts] drops the frame where
    the static proof suffices. *)
and lower_restrict (env : env) (e : Ast.expr) (es : Ast.expr list) (body : Ast.expr)
    (sp : Ast.span) : Tir.expr =
  let where_ = Filename.basename sp.Ast.file ^ ":" ^ string_of_int sp.Ast.start_line in
  let host = Lower_state.current_host ~mod_prefix:env.mod_prefix () in
  let layer_name = Lower_state.fresh_restrict_layer_name ~host in
  let layer_ty = Tir.TCon ("Layer", []) and auth_ty = Tir.TCon ("CapAuthRef", []) in
  let restrict_layer args =
    stdlib_call env "Authority.restrict_layer" [ Tir.TString; Tir.TString ] layer_ty args in
  let frame (layer : Tir.expr) : Tir.expr =
    let l = fresh_var layer_ty and s = fresh_var auth_ty in
    let r = fresh_var (ty_of_expr env e) and u = fresh_var Tir.TUnit in
    let enter = stdlib_call env Tir_names.enter_fn_name [ layer_ty ] auth_ty [ Tir.AVar l ] in
    let body' = lower_expr env body in
    Tir.ELet (l, layer,
      Tir.ELet (s, enter,
        Tir.ELet (r, body',
          Tir.ELet (u, Tir.EApp ({ Tir.v_name = "cap_restore"; v_ty = Tir.TFn ([ auth_ty ], Tir.TUnit);
                                   v_lin = Tir.Unr }, [ Tir.AVar s ]),
            Tir.EAtom (Tir.AVar r)))))
  in
  match March_caps.Scope_expr.restrict_entries es with
  | Some entries ->
    let text, scoped = literal_scope_text entries in
    Hashtbl.replace Lower_state.restrict_sites layer_name
      { Lower_state.rs_where = where_; rs_text = Some text; rs_scoped = scoped };
    let layer_fn : Tir.fn_def =
      { fn_name = layer_name; fn_params = []; fn_ret_ty = layer_ty;
        fn_body = restrict_layer [ Tir.ALit (Ast.LitString where_); Tir.ALit (Ast.LitString text) ];
        fn_kind = Tir.FnNormal } in
    Lower_state.restrict_layer_fns := layer_fn :: !Lower_state.restrict_layer_fns;
    Provenance.note_span layer_name sp;
    frame (Tir.EApp ({ Tir.v_name = layer_name; v_ty = Tir.TFn ([], layer_ty); v_lin = Tir.Unr }, []))
  | None ->
    Hashtbl.replace Lower_state.restrict_sites layer_name
      { Lower_state.rs_where = where_; rs_text = None; rs_scoped = true };
    (* [()] adds nothing to a union. *)
    let entries = List.filter (function Ast.ETuple ([], _) -> false | _ -> true) es in
    lower_atoms_k env entries (fun atoms ->
        let rec union acc = function
          | [] ->
            let t = fresh_var Tir.TString in
            Tir.ELet (t, stdlib_call env "Scope.text" [ scope_ty ] Tir.TString [ acc ],
              frame (restrict_layer [ Tir.ALit (Ast.LitString where_); Tir.AVar t ]))
          | a :: rest ->
            let v = fresh_var scope_ty in
            Tir.ELet (v, stdlib_call env "Scope.union" [ scope_ty; scope_ty ] scope_ty [ acc; a ],
              union (Tir.AVar v) rest)
        in
        match atoms with
        | [] -> failwith "internal compiler error: a computed restrict with no entries"
        | a :: rest -> union a rest)

(** [mock es with h do body end] (ocap phase 7; test builds only): the
    handler record is registered in the runtime's mock registry and a
    [ByMock(id)] layer is pushed around [body]:

    {v
      let hv = <handler> in let id = mock_register(hv) in
      let l = Authority.mock_layer(id, text) in let s = Authority.enter_fn(l) in
      let r = <body> in cap_restore(s); r
    v}

    A record literal handler that names only some fields is the kind's
    all-[None] record ([Io_ops_gen.ops_empty_name], generated into the test
    build's dispatch module) updated with them.  The type checker accepted
    only a literal scope of one mockable kind. *)
and lower_mock (env : env) (e : Ast.expr) (es : Ast.expr list) (h : Ast.expr)
    (body : Ast.expr) (_sp : Ast.span) : Tir.expr =
  incr Lower_state.mock_sites;
  let entries = match March_caps.Scope_expr.restrict_entries es with
    | Some (_ :: _ as en) -> en
    | _ -> failwith "internal compiler error: a mock scope that is not literal" in
  let text, _ = literal_scope_text entries in
  let kind = match entries with
    | (ns, _) :: _ -> String.concat "." (List.map (fun (n : Ast.name) -> n.Ast.txt) ns)
    | [] -> assert false in
  let flds = March_typecheck.Io_ops_gen.mock_fields kind in
  let h_ty = ty_of_expr env h in
  let layer_ty = Tir.TCon ("Layer", []) and auth_ty = Tir.TCon ("CapAuthRef", []) in
  let handler (k : Tir.atom -> Tir.expr) : Tir.expr =
    match h with
    | Ast.ERecord (given, _) when List.length given < List.length flds ->
      let base = fresh_var h_ty in
      let empty = { Tir.v_name = March_typecheck.Io_ops_gen.ops_empty_name kind;
                    v_ty = Tir.TFn ([], h_ty); v_lin = Tir.Unr } in
      let names = List.map (fun ((n : Ast.name), _) -> n.Ast.txt) given in
      lower_atoms_k env (List.map snd given) (fun atoms ->
          let hv = fresh_var h_ty in
          Tir.ELet (base, Tir.EApp (empty, []),
            Tir.ELet (hv, Tir.EUpdate (Tir.AVar base, List.combine names atoms),
              k (Tir.AVar hv))))
    | _ -> lower_to_atom_k env h k
  in
  handler (fun ha ->
      let id = fresh_var Tir.TInt and l = fresh_var layer_ty and s = fresh_var auth_ty in
      let r = fresh_var (ty_of_expr env e) and u = fresh_var Tir.TUnit in
      let reg = { Tir.v_name = "mock_register"; v_ty = Tir.TFn ([ h_ty ], Tir.TInt);
                  v_lin = Tir.Unr } in
      Tir.ELet (id, Tir.EApp (reg, [ ha ]),
        Tir.ELet (l, stdlib_call env "Authority.mock_layer" [ Tir.TInt; Tir.TString ] layer_ty
                       [ Tir.AVar id; Tir.ALit (Ast.LitString text) ],
          Tir.ELet (s, stdlib_call env Tir_names.enter_fn_name [ layer_ty ] auth_ty [ Tir.AVar l ],
            Tir.ELet (r, lower_expr env body,
              Tir.ELet (u, Tir.EApp ({ Tir.v_name = "cap_restore";
                                       v_ty = Tir.TFn ([ auth_ty ], Tir.TUnit);
                                       v_lin = Tir.Unr }, [ Tir.AVar s ]),
                Tir.EAtom (Tir.AVar r)))))))

(** Translate an AST expression to a TIR expression in ANF. *)
and lower_expr (env : env) (e : Ast.expr) : Tir.expr =
  match e with
  (* --- Atoms --- *)
  | Ast.ELit (lit, _) -> Tir.EAtom (Tir.ALit lit)

  | Ast.EVar { txt = name; span; _ } ->
    let name = resolve_use_alias env name in
    (match String.index_opt name '.' with
     | Some i -> !_ensure_module_lowered env (String.sub name 0 i)
     | None -> ());
    if Hashtbl.mem Lower_state._poly_let_uses name then
      Lower_state.note_poly_let_use name (ty_of_span env span);
    let ty = match Hashtbl.find_opt _fn_param_types name with
      | Some param_ty -> param_ty
      | None -> ty_of_span env span
    in
    Tir.EAtom (Tir.AVar { v_name = name; v_ty = ty; v_lin = Tir.Unr })

  (* --- Let bindings --- *)
  (* A [let] in value position (the last expression of a block) has type [()]
     (typecheck's [infer_block]), not the type of its right-hand side.  It
     used to lower to the RHS's value, so [let _ = println(..)] as the last
     line of [main] returned the [Ok(())] cell to a caller expecting [()]
     and nothing released it.  Lower it as a block statement followed by
     [()] instead: the binding is dead, and Perceus releases it. *)
  | Ast.ELet (_, sp) ->
    lower_expr env (Ast.EBlock ([e], sp))

  (* --- Blocks → right-nested ELet --- *)
  | Ast.EBlock ([], _) -> Tir.EAtom (Tir.ALit (Ast.LitAtom "unit"))
  | Ast.EBlock ([e], _) when (match e with Ast.ELet _ -> false | _ -> true) ->
    lower_expr env e
  | Ast.EBlock (Ast.ELet (b, _) :: rest, sp) ->
    let rhs = lower_expr env b.bind_expr in
    (* Register the let-bound pattern names in _fn_param_types for the
       duration of lowering the rest of the block.  Without this, a bare
       reference to the bound name (e.g. [html] after [let html = ...]) is
       rewritten through [_use_aliases], turning a local into a global
       function reference (e.g. [html] → [Response.html]).  Save any shadowed
       entries (function parameters or outer let-bindings with the same name)
       and restore them afterwards. *)
    let pat_names = Lower_match.collect_pat_names b.bind_pat in
    let saved_shadowed : (string * Tir.ty) list =
      List.filter_map (fun (name, _) ->
        match Hashtbl.find_opt _fn_param_types name with
        | Some ty -> Some (name, ty)
        | None -> None) pat_names
    in
    let installed = List.map (fun (name, sp) ->
        let t = ty_of_span env sp in
        Hashtbl.replace _fn_param_types name t;
        (name, t)) pat_names in
    (* #1173: an unannotated `let x = e` whose type still holds a type
       variable is GENERALIZED (no value restriction), so [rhs] was lowered at
       the scheme's residual type: `let x = None` is `alloc None('a)()`,
       which codegen encodes under the erased Option(TVar) niche convention
       (None = raw null).  A use at a concrete type whose representation
       differs (Option(Float), Option(()), Option(Option(_)): Boxed) then
       decodes the null as a heap cell and faults at 0x8.  Record the types
       the rest of the block uses [x] at, and when they all agree, lower the
       binding at that type instead (see [poly_let_specialisation]). *)
    let poly_track = match b.bind_pat, b.bind_ty with
      | Ast.PatVar n, None ->
        (match List.assoc_opt n.txt installed with
         | Some t when poly_let_candidate t && poly_let_rhs_ok env b.bind_expr ->
           let saved = Hashtbl.find_opt Lower_state._poly_let_uses n.txt in
           let uses = ref [] in
           Hashtbl.replace Lower_state._poly_let_uses n.txt (t, uses);
           Some (n.txt, t, saved, uses)
         | _ -> None)
      | _ -> None
    in
    let body =
      Fun.protect
        ~finally:(fun () -> match poly_track with
          | Some (name, _, Some prev, _) ->
            Hashtbl.replace Lower_state._poly_let_uses name prev
          | Some (name, _, None, _) -> Hashtbl.remove Lower_state._poly_let_uses name
          | None -> ())
        (fun () -> lower_expr env (Ast.EBlock (rest, sp)))
    in
    List.iter (fun (name, _) -> Hashtbl.remove _fn_param_types name) pat_names;
    List.iter (fun (name, ty) -> Hashtbl.replace _fn_param_types name ty) saved_shadowed;
    (match b.bind_pat with
     | Ast.PatVar n ->
       let v : Tir.var = {
         v_name = n.txt;
         v_ty = (match b.bind_ty with Some t -> lower_ty t | None -> ty_of_expr env b.bind_expr);
         v_lin = lower_linearity b.bind_lin;
       } in
       (match poly_track with
        | Some (_, installed_ty, _, uses) ->
          (match poly_let_specialisation v.v_ty installed_ty !uses with
           | Some (s, use_ty) ->
             (* An enclosing poly binding used only through this one
                (`let x = None; let y = x; y`) recorded its use at THIS
                binding's type variable; now that it is known, pass it on so
                the enclosing binding specialises too. *)
             Hashtbl.iter (fun _ (_, outer_uses) ->
                 outer_uses := List.map (Mono.subst_ty s) !outer_uses)
               Lower_state._poly_let_uses;
             Tir.ELet ({ v with v_ty = use_ty }, Mono.subst_expr s rhs,
                       retype_var_uses n.txt use_ty body)
           | None -> Tir.ELet (v, rhs, body))
        | None -> Tir.ELet (v, rhs, body))
     | Ast.PatTuple (_, _) | Ast.PatRecord (_, _) ->
       (* This arm now also carries the record case (`let { x, y } = r`) via
          bind_subpat's PatRecord case below; the local names ($p, rhs_tuple_ty)
          stay tuple-flavored to keep the diff small, but the logic is generic
          over any irrefutable compound pattern.
          let (a, b, ...) = rhs  →  let $p = rhs; let a = $p.$fv0; let b = $p.$fv1; …
          Recover the tuple's element types from the rhs and give each field var
          its concrete type.  Tuple scalar fields are stored low-bit tagged; a
          field var left at TVar makes ELet trust the raw ptr load (no untag), so
          int_to_string(field) prints (n<<1)|1.  The match-pattern path already
          propagates element types from the scrutinee's tuple type — mirror it.

          Sub-patterns may themselves be compound (a NESTED tuple, e.g.
          `let ((a,b),(c,d)) = ...`), so recurse via [bind_subpat] instead of
          only handling a leaf [PatVar] per element.  The prior version matched
          `PatVar` and dropped every other element (`| _ -> inner`), leaving a
          nested tuple's leaf vars unbound — they then resolved to undefined
          global fn references (`call ptr @a()`) and clang rejected the module.
          This mirrors the match path (compile_matrix), which decomposes nested
          tuple patterns field-by-field. *)
       let rhs_tuple_ty = match b.bind_ty with
         | Some t -> lower_ty t
         | None -> ty_of_expr env b.bind_expr in
       (* Recursively bind an irrefutable sub-pattern [pat] over the scrutinee
          atom [scrut] (of type [scrut_ty]), wrapping [inner].  Handles the
          shapes a `let` binding can take: wildcard (skip), var (bind), as-var
          (bind outer name + recurse), and nested tuple (decompose fields). *)
       let rec bind_subpat (scrut : Tir.atom) (scrut_ty : Tir.ty)
           (pat : Ast.pattern) (inner : Tir.expr) : Tir.expr =
         match pat with
         | Ast.PatWild _ -> inner
         | Ast.PatVar n ->
           let fv : Tir.var = { v_name = n.txt; v_ty = scrut_ty; v_lin = Tir.Lin } in
           Tir.ELet (fv, Tir.EAtom scrut, inner)
         | Ast.PatAs (sub, n, _) ->
           let fv : Tir.var = { v_name = n.txt; v_ty = scrut_ty; v_lin = Tir.Lin } in
           Tir.ELet (fv, Tir.EAtom scrut, bind_subpat scrut scrut_ty sub inner)
         | Ast.PatTuple (subs, _) ->
           let elem_tys = match scrut_ty with Tir.TTuple ts -> ts | _ -> [] in
           let elem_ty_at i = match List.nth_opt elem_tys i with
             | Some t -> t
             | None -> unknown_ty in
           (* fold_right so field 0 is the outermost let *)
           List.fold_right (fun (i, sub) acc ->
             match sub with
             | Ast.PatWild _ -> acc  (* wildcard element → no binding *)
             | Ast.PatVar n ->
               (* Bind the field directly, skipping an intermediate copy let —
                  preserves the original RC-friendly single-level shape. *)
               let fv : Tir.var = { v_name = n.txt; v_ty = elem_ty_at i; v_lin = Tir.Lin } in
               Tir.ELet (fv, Tir.EField (scrut, Tir_names.fv_field i), acc)
             | _ ->
               (* Compound element (nested tuple / as-pattern): bind a fresh var
                  to the field, then recurse into it. *)
               let ety = elem_ty_at i in
               let fname = fresh_name "p" in
               let fv : Tir.var = { v_name = fname; v_ty = ety; v_lin = Tir.Lin } in
               Tir.ELet (fv, Tir.EField (scrut, Tir_names.fv_field i),
                 bind_subpat (Tir.AVar fv) ety sub acc)
           ) (List.mapi (fun i p -> (i, p)) subs) inner
         | Ast.PatRecord (fs, _) ->
           (* let { x: a, y: b } = r  →  let a = r.x; let b = r.y; …
              Mirrors the PatTuple arm above: each field gets its concrete
              type so scalar fields are loaded with the right tagging, and
              compound sub-patterns recurse through a fresh intermediate. *)
           let field_ty name =
             match scrut_ty with
             | Tir.TRecord fts ->
               (match List.assoc_opt name fts with
                | Some t -> t
                | None -> unknown_ty)
             | _ -> unknown_ty
           in
           List.fold_right (fun ((n : Ast.name), sub) acc ->
             let fname_txt = n.Ast.txt in
             match sub with
             | Ast.PatWild _ -> acc   (* wildcard field → no binding *)
             | Ast.PatVar vn ->
               let fty =
                 match field_ty fname_txt with
                 | t when t = unknown_ty -> ty_of_span env vn.Ast.span
                 | t -> t
               in
               let fv : Tir.var =
                 { v_name = vn.Ast.txt; v_ty = fty; v_lin = Tir.Lin } in
               Tir.ELet (fv, Tir.EField (scrut, fname_txt), acc)
             | _ ->
               let fty = field_ty fname_txt in
               let tmp = fresh_name "p" in
               let fv : Tir.var =
                 { v_name = tmp; v_ty = fty; v_lin = Tir.Lin } in
               Tir.ELet (fv, Tir.EField (scrut, fname_txt),
                 bind_subpat (Tir.AVar fv) fty sub acc)
           ) fs inner
         | _ ->
           (* Refutable sub-patterns in an irrefutable `let` are still not
              decomposed here — such a `let` is a type error upstream. *)
           inner
       in
       let tname = fresh_name "p" in
       (* The tuple temp is an ordinary owned aggregate: only its field binders
          are marked linear.  Marked [Lin] it was exempt from Perceus's
          scope-end aggregate drop, so `let (a, b) = f(..)` leaked the pair
          cell and every reference it held whenever the fields were used
          (borrowed, dup'd at each consuming use) rather than moved. *)
       let tv : Tir.var = { v_name = tname; v_ty = rhs_tuple_ty; v_lin = Tir.Unr } in
       let body_with_fields = bind_subpat (Tir.AVar tv) rhs_tuple_ty b.bind_pat body in
       Tir.ELet (tv, rhs, body_with_fields)
     | _ ->
       let bind_name = fresh_name "p" in
       let v : Tir.var = {
         v_name = bind_name;
         v_ty = (match b.bind_ty with Some t -> lower_ty t | None -> ty_of_expr env b.bind_expr);
         v_lin = lower_linearity b.bind_lin;
       } in
       Tir.ELet (v, rhs, body))
  (* --- ELetFn as block statement → bind function name in rest of block --- *)
  | Ast.EBlock (Ast.ELetFn (name, params, ret_ty_ann, fn_body, _) :: rest, sp) ->
    let fn_name = name.Ast.txt in
    Provenance.note_local fn_name name.Ast.span;
    let params' = List.map (fun (p : Ast.param) ->
        { Tir.v_name = p.param_name.txt;
          v_ty = (match p.param_ty with Some t -> lower_ty t | None -> ty_of_span env p.param_name.span);
          v_lin = lower_linearity p.param_lin }
      ) params in
    (* Install fn_name → self_ty so that both recursive self-calls inside the
       body and uses in the block continuation get the correct TFn type.
       Without this, ty_of_span returns TVar("_") for stdlib code that has no
       type_map entry, causing ECallPtr to emit wrong LLVM param types (all ptr
       instead of e.g. i64 for Int params). Save/restore to handle shadowing. *)
    let ret_ty_pre = match ret_ty_ann with Some t -> lower_ty t | None -> unknown_ty in
    let param_tys' = List.map (fun v -> v.Tir.v_ty) params' in
    let self_ty_pre = Tir.TFn (param_tys', ret_ty_pre) in
    let saved_fn = Hashtbl.find_opt _fn_param_types fn_name in
    Hashtbl.replace _fn_param_types fn_name self_ty_pre;
    (* The params shadow import aliases inside the body.  Registering only
       [fn_name] above left them unbound as far as [resolve_use_alias] is
       concerned, so a param whose name matched an imported fn — depot's
       `fn go(i, acc)` against stdlib's [Logger.i], reached by any file with
       `import Logger` — lowered to that fn's address instead of the
       parameter. *)
    let fn_body' =
      Lower_state.with_scope_locals
        (List.map (fun (v : Tir.var) -> v.Tir.v_name) params')
        (fun () ->
           (* A local `fn go` hosts its own lambdas: [$lam0_<host>_go]. *)
           Lower_state.with_host
             (Lower_state.current_host ~mod_prefix:env.mod_prefix () ^ "$" ^ fn_name)
             (fun () -> lower_expr env fn_body))
    in
    let ret_ty = match ret_ty_ann with Some t -> lower_ty t | None -> ty_of_expr env fn_body in
    let fn : Tir.fn_def = {
      fn_name; fn_params = params'; fn_ret_ty = ret_ty; fn_body = fn_body';
      (* Block-statement `fn name(...) do ... end` → same ELetRec([fn], AVar fn)
         lambda-creation shape as ELam; defun's lift_lambda consumes it and
         mints a fresh FnApply fn_def, so FnLambda never reaches borrow/perceus. *)
      fn_kind = Tir.FnLambda;
    } in
    let fn_var : Tir.var = {
      v_name = fn_name;
      v_ty = Tir.TFn (param_tys', ret_ty);
      v_lin = Tir.Unr
    } in
    (* Update with final ret_ty before lowering the continuation *)
    Hashtbl.replace _fn_param_types fn_name fn_var.v_ty;
    let fn_expr = Tir.ELetRec ([fn], Tir.EAtom (Tir.AVar fn_var)) in
    let block_body = lower_expr env (Ast.EBlock (rest, sp)) in
    (match saved_fn with
     | Some t -> Hashtbl.replace _fn_param_types fn_name t
     | None -> Hashtbl.remove _fn_param_types fn_name);
    Tir.ELet (fn_var, fn_expr, block_body)
  | Ast.EBlock (e :: rest, sp) ->
    let e' = lower_expr env e in
    let body = lower_expr env (Ast.EBlock (rest, sp)) in
    (match if drops_fresh_value e' then ty_of_expr env e else Tir.TUnit with
     | Tir.TUnit | Tir.TTuple [] | Tir.TInt | Tir.TFloat | Tir.TBool ->
       Tir.ESeq (e', body)
     | v_ty ->
       let v : Tir.var = { v_name = fresh_name "p"; v_ty; v_lin = Tir.Unr } in
       Tir.ELet (v, e', body))

  (* --- Scope values and `restrict` (ocap phase 5) ---
     A scope expression (a constructor written with a capability path,
     classified by [March_caps.Scope_expr], the classifier the type checker
     and the interpreter share) is a [Scope] value: [Scope.literal(text)]
     when every argument is literal, [Scope.build(kind, strings, options)]
     (a [Result(Scope, ScopeError)]) when one is computed.  [+] at type
     [Scope] is [Scope.union] (a [+] of literals folds to one literal).  A
     [restrict] block enters a [ByRestrict(where)] frame around its body:
     see [lower_restrict]. *)
  | Ast.ECon ({ txt; _ }, _, _) when March_caps.Scope_expr.is_cap_path txt ->
    lower_scope_expr env e
  | Ast.EApp (Ast.EVar { txt = "+"; _ }, [ a; b ], _) when is_scope_ty (ty_of_expr env e) ->
    (match March_caps.Scope_expr.classify e with
     | March_caps.Scope_expr.Literal _ -> lower_scope_expr env e
     | _ ->
       lower_atoms_k env [ a; b ] (fun atoms ->
           stdlib_call env "Scope.union" [ scope_ty; scope_ty ] scope_ty atoms))
  | Ast.ERestrict (es, body, sp) -> lower_restrict env e es body sp
  | Ast.EMock (es, h, body, sp) -> lower_mock env e es h body sp

  (* --- If → ECase on bool (CPS for condition) --- *)
  | Ast.EIf (cond, then_e, else_e, _) ->
    lower_to_atom_k env cond (fun cond_atom ->
      let then' = lower_expr env then_e in
      let else' = lower_expr env else_e in
      Tir.ECase (cond_atom,
        [{ br_tag = Tir_names.synthetic_true_tag; br_vars = []; br_body = then' }],
        Some else'))

  (* --- `a && b` / `a || b` → ECase on [a], so [b] runs only when [a] does
     not decide the result (core-march.md §4.4.1; the interpreter does the
     same in eval.ml).  A right operand that cannot fail and has no effect
     ([eager_safe]: a variable, a literal, or a scalar comparison / `+ - *`
     / `!` / `&&` / `||` over those) keeps the strict builtin, which emits
     one `and`/`or` instead of a branch; evaluating it early is
     unobservable, and a tight guard chain (`i >= 0 && i < n && …`) stays
     branch-free. --- *)
  | Ast.EApp (Ast.EVar { txt = ("&&" | "||") as op; _ }, [a; b], _)
    when not (eager_safe env b) ->
    let bool_lit v = Tir.EAtom (Tir.ALit (Ast.LitBool v)) in
    lower_to_atom_k env a (fun a_atom ->
      let b' = lower_expr env b in
      let on_true, on_false =
        if op = "&&" then (b', bool_lit false) else (bool_lit true, b') in
      Tir.ECase (a_atom,
        [{ br_tag = Tir_names.synthetic_true_tag; br_vars = []; br_body = on_true }],
        Some on_false))

  (* --- match do cond_arm* end → nested ECase on bools --- *)
  | Ast.ECond (arms, _) ->
    let panic_var : Tir.var = {
      Tir.v_name = "panic"; Tir.v_ty = Tir.TCon ("Never", []); Tir.v_lin = Tir.Unr } in
    let no_match = Tir.EApp (panic_var, [Tir.ALit (Ast.LitString "non-exhaustive match do")]) in
    let rec lower_cond = function
      | [] -> no_match
      | (cond_e, body_e) :: rest ->
        lower_to_atom_k env cond_e (fun cond_atom ->
          let body' = lower_expr env body_e in
          let rest' = lower_cond rest in
          Tir.ECase (cond_atom,
            [{ br_tag = Tir_names.synthetic_true_tag; br_vars = []; br_body = body' }],
            Some rest'))
    in
    lower_cond arms

  (* --- Tuples (CPS for elements) --- *)
  | Ast.ETuple (es, _) ->
    lower_atoms_k env es (fun atoms -> Tir.ETuple atoms)

  (* --- Records (CPS for field values) --- *)
  | Ast.ERecord (fields, _) ->
    let names = List.map (fun (n, _) -> n.Ast.txt) fields in
    let exprs = List.map snd fields in
    lower_atoms_k env exprs (fun atoms ->
      Tir.ERecord (List.combine names atoms))

  | Ast.ERecordUpdate (base, updates, _) ->
    lower_to_atom_k env base (fun base_atom ->
      let names = List.map (fun (n, _) -> n.Ast.txt) updates in
      let exprs = List.map snd updates in
      lower_atoms_k env exprs (fun atoms ->
        Tir.EUpdate (base_atom, List.combine names atoms)))

  | Ast.EField (e, { txt = name; _ }, _) ->
    lower_to_atom_k env e (fun a -> Tir.EField (a, name))

  (* --- Session-typed channel builtins (binary) --- *)
  | Ast.EApp (Ast.EVar { txt = name; span }, _, _)
    when List.mem name interpreter_only_builtins
         && not (Hashtbl.mem !_current_module_fns name)
         && not (Lower_state.is_local_binding name) ->
    raise (March_errors.Errors.Diagnostic_exn
             (March_errors.Errors.make ~code:March_errors.Errors.Code.compiled_unsupported ~span
                (Printf.sprintf "`%s` %s" name
                   (List.assoc name interpreter_only_builtin_reasons))))
  (* --- panic / todo / unreachable: record the call site first, so a
     Diagnostics crash report can say where the panic was called (Rust's
     track_caller for the three diverging prelude functions; march_runtime.c's
     march_panic_site).  The site call goes right before the call and costs
     nothing unless the panic happens (a message whose evaluation panics
     first consumes the site itself, which names the same line).  Not for a
     local binding of the same name, nor inside the prelude: a panic raised
     there (Option.unwrap, ...) reports no location, as the interpreter does.
     [_current_module_fns] cannot tell a user's own top-level `panic` apart:
     the prelude's functions are in it too.  Such a function, if it does not
     panic, leaves a site the next siteless panic would report; every panic
     clears it, so the window is one panic.  [panic_site_lowering] marks the call while it is
     lowered again below, so this arm does not match it twice. --- *)
  | Ast.EApp (Ast.EVar { txt = ("panic" | "todo" | "unreachable") as name; _ }, _, sp) as call
    when sp.Ast.start_line > 0
         && Filename.basename sp.Ast.file <> "prelude.march"
         && (match !panic_site_lowering with Some c -> c != call | None -> true)
         && not (Lower_state.is_local_binding name) ->
    let site_var : Tir.var = {
      Tir.v_name = "__panic_site";
      v_ty = Tir.TFn ([Tir.TString; Tir.TInt; Tir.TInt; Tir.TInt], Tir.TUnit);
      v_lin = Tir.Unr } in
    (* The call's columns on its first line, for the stderr report's caret;
       end 0 when the call runs past that line. *)
    let end_col = if sp.Ast.end_line = sp.Ast.start_line then sp.Ast.end_col else 0 in
    let site = Tir.EApp (site_var,
                         [Tir.ALit (Ast.LitString (Provenance.display_file sp.Ast.file));
                          Tir.ALit (Ast.LitInt sp.Ast.start_line);
                          Tir.ALit (Ast.LitInt sp.Ast.start_col);
                          Tir.ALit (Ast.LitInt end_col)]) in
    let saved = !panic_site_lowering in
    panic_site_lowering := Some call;
    let lowered =
      Fun.protect ~finally:(fun () -> panic_site_lowering := saved)
        (fun () -> lower_expr env call) in
    Tir.ESeq (site, lowered)
  (* A whole ~H template: see Lower_state.html_render_native. *)
  | Ast.EApp (Ast.EVar { txt = "IOList.html_template"; _ }, [lst], _)
    when !Lower_state.html_render_native && html_template_parts lst <> None ->
    let parts = Option.get (html_template_parts lst) in
    (* An injected fragment (code -2) is the argument of the
       `IOList.from_string(frag)` the desugar wrote, so it is a String.  Its
       type is NOT looked up by span: the desugar builds the injected call
       (CSRF.tag_string(conn), an island's IOList.to_string(render(...))) with
       the whole template's span, where the type_map records the template's
       type, IOList.  Under that type the emitter linked the String into the
       result as an IOList node and Perceus dropped the borrowed String with
       __drop$IOList, which walks its bytes as pointers: a ~H form with
       `conn` in scope crashed when the page was freed. *)
    let part_ty (code, e) = if code = -2 then Tir.TString else ty_of_expr env e in
    let rec lower_parts ps k = match ps with
      | [] -> k []
      | (-2, e) :: rest ->
        let v = fresh_var Tir.TString in
        Tir.ELet (v, lower_expr env e,
                  lower_parts rest (fun atoms -> k (Tir.AVar v :: atoms)))
      | (_, e) :: rest ->
        lower_to_atom_k env e (fun a -> lower_parts rest (fun atoms -> k (a :: atoms)))
    in
    lower_parts parts (fun atoms ->
      let args = List.concat (List.map2 (fun (code, _) a ->
          [Tir.ALit (Ast.LitInt code); a]) parts atoms) in
      let arg_tys = List.concat (List.map (fun p -> [Tir.TInt; part_ty p]) parts) in
      Tir.EApp ({ Tir.v_name = "html_render";
                  v_ty = Tir.TFn (arg_tys, Tir.TCon ("IOList", []));
                  v_lin = Tir.Unr }, args))

  (* IOList.to_string on the native backend: march_iolist_to_string, one
     sizing pass and one copy, no per-leaf cons cells. *)
  | Ast.EApp (Ast.EVar { txt = "IOList.to_string"; _ }, [iol], _)
    when !Lower_state.html_render_native ->
    lower_to_atom_k env iol (fun a ->
      Tir.EApp ({ Tir.v_name = "iolist_to_string";
                  v_ty = Tir.TFn ([Tir.TCon ("IOList", [])], Tir.TString);
                  v_lin = Tir.Unr }, [a]))

  | Ast.EApp (Ast.EVar { txt = "Chan.new"; _ }, [proto_arg], _) ->
    lower_to_atom_k env proto_arg (fun proto' ->
      let fn_var : Tir.var = {
        v_name = "chan_new"; v_ty = Tir.TFn ([Tir.TString], Tir.TTuple [Tir.TCon ("Chan", []); Tir.TCon ("Chan", [])]);
        v_lin = Tir.Unr } in
      Tir.EApp (fn_var, [proto']))

  | Ast.EApp (Ast.EVar { txt = "Chan.send"; _ }, [ch_arg; val_arg], _) ->
    lower_to_atom_k env ch_arg (fun ch' ->
      lower_to_atom_k env val_arg (fun val' ->
        let fn_var : Tir.var = {
          v_name = "chan_send"; v_ty = Tir.TFn ([Tir.TCon ("Chan", []); Tir.TPtr Tir.TUnit], Tir.TCon ("Chan", []));
          v_lin = Tir.Unr } in
        Tir.EApp (fn_var, [ch'; val'])))

  | Ast.EApp (Ast.EVar { txt = "Chan.recv"; _ }, [ch_arg], _) ->
    lower_to_atom_k env ch_arg (fun ch' ->
      let fn_var : Tir.var = {
        v_name = "chan_recv"; v_ty = Tir.TFn ([Tir.TCon ("Chan", [])], Tir.TTuple [Tir.TPtr Tir.TUnit; Tir.TCon ("Chan", [])]);
        v_lin = Tir.Unr } in
      Tir.EApp (fn_var, [ch']))

  | Ast.EApp (Ast.EVar { txt = "Chan.close"; _ }, [ch_arg], _) ->
    lower_to_atom_k env ch_arg (fun ch' ->
      let fn_var : Tir.var = {
        v_name = "chan_close"; v_ty = Tir.TFn ([Tir.TCon ("Chan", [])], Tir.TUnit);
        v_lin = Tir.Unr } in
      Tir.EApp (fn_var, [ch']))

  | Ast.EApp (Ast.EVar { txt = "Chan.choose"; _ }, [ch_arg; label_arg], _) ->
    lower_to_atom_k env ch_arg (fun ch' ->
      lower_to_atom_k env label_arg (fun label' ->
        let fn_var : Tir.var = {
          v_name = "chan_choose"; v_ty = Tir.TFn ([Tir.TCon ("Chan", []); Tir.TPtr Tir.TUnit], Tir.TCon ("Chan", []));
          v_lin = Tir.Unr } in
        Tir.EApp (fn_var, [ch'; label'])))

  | Ast.EApp (Ast.EVar { txt = "Chan.offer"; _ }, [ch_arg], _) ->
    lower_to_atom_k env ch_arg (fun ch' ->
      let fn_var : Tir.var = {
        v_name = "chan_offer"; v_ty = Tir.TFn ([Tir.TCon ("Chan", [])], Tir.TTuple [Tir.TPtr Tir.TUnit; Tir.TCon ("Chan", [])]);
        v_lin = Tir.Unr } in
      Tir.EApp (fn_var, [ch']))

  (* --- Multi-party session type builtins --- *)
  | Ast.EApp (Ast.EVar { txt = "MPST.new"; _ }, [proto_arg], sp) ->
    (* Derive the role count from the result type (TTuple of N TChan endpoints). *)
    let n_roles = match ty_of_span env sp with
      | Tir.TTuple ts -> List.length ts
      | _ -> 3  (* fallback — shouldn't happen for well-typed code *)
    in
    (* Resolve the protocol's sorted role list so the runtime can register
       role_names[] in tuple-position order (name-based routing must line up
       with the endpoint tuple positions).  Empty string ⇒ runtime falls back
       to lazy first-encounter registration. *)
    let proto_name = match proto_arg with
      | Ast.ECon (n, [], _) | Ast.EVar n -> n.txt
      | _ -> ""
    in
    let roles_csv =
      match Hashtbl.find_opt _protocol_roles proto_name with
      | Some roles -> String.concat "," roles
      | None -> ""
    in
    lower_to_atom_k env proto_arg (fun proto' ->
      let n_atom = Tir.ALit (March_ast.Ast.LitInt n_roles) in
      let roles_atom = Tir.ALit (March_ast.Ast.LitString roles_csv) in
      let fn_var : Tir.var = {
        v_name = "mpst_new"; v_ty = Tir.TFn ([Tir.TString; Tir.TInt; Tir.TString], Tir.TPtr Tir.TUnit);
        v_lin = Tir.Unr } in
      Tir.EApp (fn_var, [proto'; n_atom; roles_atom]))

  | Ast.EApp (Ast.EVar { txt = "MPST.send"; _ }, [ch_arg; role_arg; val_arg], _) ->
    (* Lower role name to a string for the runtime's name→index lookup. *)
    let role_name = match role_arg with
      | Ast.ECon (n, [], _) | Ast.EVar n -> n.txt
      | Ast.EAtom (s, [], _) | Ast.ELit (Ast.LitAtom s, _) -> s
      | _ -> "unknown"
    in
    lower_to_atom_k env ch_arg (fun ch' ->
      lower_to_atom_k env val_arg (fun val' ->
        let role_str = Tir.ALit (March_ast.Ast.LitString role_name) in
        let fn_var : Tir.var = {
          v_name = "mpst_send"; v_ty = Tir.TFn ([Tir.TCon ("Chan", []); Tir.TString; Tir.TPtr Tir.TUnit], Tir.TCon ("Chan", []));
          v_lin = Tir.Unr } in
        Tir.EApp (fn_var, [ch'; role_str; val'])))

  | Ast.EApp (Ast.EVar { txt = "MPST.recv"; _ }, [ch_arg; role_arg], _) ->
    let role_name = match role_arg with
      | Ast.ECon (n, [], _) | Ast.EVar n -> n.txt
      | Ast.EAtom (s, [], _) | Ast.ELit (Ast.LitAtom s, _) -> s
      | _ -> "unknown"
    in
    lower_to_atom_k env ch_arg (fun ch' ->
      let role_str = Tir.ALit (March_ast.Ast.LitString role_name) in
      let fn_var : Tir.var = {
        v_name = "mpst_recv"; v_ty = Tir.TFn ([Tir.TCon ("Chan", []); Tir.TString], Tir.TTuple [Tir.TPtr Tir.TUnit; Tir.TCon ("Chan", [])]);
        v_lin = Tir.Unr } in
      Tir.EApp (fn_var, [ch'; role_str]))

  | Ast.EApp (Ast.EVar { txt = "MPST.close"; _ }, [ch_arg], _) ->
    lower_to_atom_k env ch_arg (fun ch' ->
      let fn_var : Tir.var = {
        v_name = "mpst_close"; v_ty = Tir.TFn ([Tir.TCon ("Chan", [])], Tir.TUnit);
        v_lin = Tir.Unr } in
      Tir.EApp (fn_var, [ch']))

  (* `self()` inside an actor handler, where [Lower_actor] has bound `self`
     as a local Pid: the typechecker accepts it as the same value as a bare
     `self` (a zero-arg call of a value is the value), so lower it as one.
     Without this arm it lowered to an indirect call THROUGH the actor
     pointer (SIGBUS).  Outside a handler `self` is not registered as a
     local Pid and the call reaches the `self` builtin (march_self). *)
  | Ast.EApp ((Ast.EVar { txt; _ } as self_var), [], _)
    when txt = Tir_names.actor_self_binder
      && (match Hashtbl.find_opt _fn_param_types txt with
          | Some (Tir.TCon ("Pid", _)) -> true
          | _ -> false) ->
    lower_expr env self_var

  | Ast.EApp (Ast.EVar name, args, sp)
    when March_ast.Vault_dispatch.resolve name.txt args sp <> None ->
    let target, stamp = Option.get (March_ast.Vault_dispatch.resolve name.txt args sp) in
    (* The generated callee has no inferred signature of its own at this
       site. Preserve the original result type so Perceus can drop it. *)
    let arg_tys = List.map (ty_of_expr env) args @ [Tir.TString] in
    lower_atoms_k env args (fun atoms ->
      stdlib_call env target arg_tys (ty_of_span env sp)
        (atoms @ [Tir.ALit (Ast.LitString stamp)]))

  (* The typed remote send: the typechecker recorded the message type per
     site (Typecheck_caps.check_node_send_sites); rewrite to the explicit
     form and lower THAT, so downstream sees an ordinary call of a stdlib
     function and a direct call of the derived encoder.  The rewrite itself
     lives beside the table so the interpreter's is the same one. *)
  | Ast.EApp (Ast.EVar { txt = ("Node.send" | "Node.enqueue" | "Node.accepts" | "Node.accepts_tag"
                              | "Node.schema_matches" | "Node.schema_of"); _ }, _, _)
    when March_ast.Json_dispatch.node_send_rewrite e <> None ->
    (match March_ast.Json_dispatch.node_send_rewrite e with
     | Some e' -> lower_expr env e'
     | None -> assert false)

  (* `march_version()` is a compile-time constant: fold it to the compiler's
     own version string (dune-project), the same value the interpreter
     returns, instead of a C literal that drifts from both. *)
  | Ast.EApp (Ast.EVar { txt = "march_version"; _ }, ([] | [ _ ]), sp)
    when not (Hashtbl.mem !_current_module_fns "march_version")
         && not (Lower_state.is_local_binding "march_version") ->
    lower_expr env (Ast.ELit (Ast.LitString March_ast.March_version.version, sp))

  (* `tap(x)` returns `x`.  The interpreter also pushes `x` onto its tap bus,
     which only the REPL drains (Repl, via Eval.tap_drain); a compiled program
     has no REPL and so no reader of that bus, which makes the identity the
     compiled program's whole observable behaviour.  Lowering to the argument
     itself (evaluated exactly once, in place) also avoids a polymorphic C
     identity whose erased-slot ABI would have to be re-derived per type.
     A first-class `tap` (not applied) is rejected with a positioned error in
     [lower_to_atom_k]'s EVar arm. *)
  | Ast.EApp (Ast.EVar { txt = "tap"; _ }, [ arg ], _)
    when not (Hashtbl.mem !_current_module_fns "tap")
         (* a parameter or let-bound local named `tap` shadows the builtin *)
         && not (Lower_state.is_local_binding "tap") ->
    lower_expr env arg

  (* --- Function application (CPS: all args must be atoms) --- *)
  | Ast.EApp (f_expr, args, call_sp) ->
    (* Check for default-arg dispatch: if f is a plain EVar that names a
       default-arg function (tracked via [_default_dispatch]), rewrite the
       call to the appropriate arity-mangled version (e.g. greet$1, greet$2). *)
    (* `from_json` dispatches on its RESULT type, so no pass downstream of here
       can pick an implementation: the argument is a JsonValue in every impl,
       and Mono's [return_position_single_impl] can only resolve the case where
       exactly ONE impl exists module-wide.  The typechecker is the one pass
       that knows the target, and it records it per call site
       (March_ast.Json_dispatch, written by the capability sweep in
       Typecheck_caps).  Rewrite to that impl's mangled symbol so everything
       downstream sees an ordinary direct call.

       Keyed on the CALL's span, not the callee's: two `from_json` calls in one
       expression share nothing else, and the generated island bridges put both
       of theirs on the same line (which is why those are span-uniquified). *)
    let json_dispatch_rewrite =
      match f_expr with
      | Ast.EVar { txt = ("from_json" | "from_json_events") as jname;
                   span = fn_span } ->
        (match March_ast.Json_dispatch.find call_sp with
         | None -> None
         | Some tname ->
           let iface =
             if jname = "from_json" then "JsonFrom" else "JsonFromEvents" in
           let symbol = iface ^ "$" ^ tname ^ "." ^ jname in
           (* A type whose short name is shared is lowered under its
              module-qualified name. *)
           let symbol =
             Option.value ~default:symbol
               (Hashtbl.find_opt Lower_state._json_decoder_aliases symbol) in
           Some (Ast.EVar { txt = symbol; span = fn_span }))
      | _ -> None
    in
    let resolved_f = match json_dispatch_rewrite with
      | Some rewritten -> rewritten
      | None ->
      match f_expr with
      | Ast.EVar { txt = name; span = fn_span } ->
        let n_args = List.length args in
        (match Hashtbl.find_opt !_default_dispatch name with
         | Some arity_map ->
           (match List.assoc_opt n_args arity_map with
            | Some mangled -> Ast.EVar { txt = mangled; span = fn_span }
            | None -> f_expr)
         | None ->
           (* Check for interface method resolution: redirect to the mangled
              impl function based on the concrete type of the first argument.
              BUT if the current module defines a free function with this exact
              name (e.g. the user wrote `fn show(...)`, colliding with the Show
              interface method), that definition shadows the interface for calls
              in this module — matching the typechecker's overload resolution.
              Without this, `show(someOption)` would dispatch to Show$Option.show
              (String) while typecheck bound it to the user's `show` (Int),
              feeding a String where an Int is expected.
              A LOCAL binding of the name (parameter, let, pattern variable,
              lambda param) shadows the interface method the same way: the
              call goes through the closure the local holds. *)
           (match args with
            | first_arg :: _
              when not (Hashtbl.mem !_current_module_fns name)
                && not (Lower_state.is_local_binding name)
                (* A user module's fn named like an interface method
                   (`Util.eq`): the call is the user's fn, never the method
                   [resolve_iface_method] finds by stripping the module
                   prefix.  See [Lower_state._entry_builtin_shadows]. *)
                && not (Lower_state.names_user_fn env name)
                (* The REPL/JIT has no such renaming: a module typed at the
                   prompt or imported was compiled by an earlier fragment
                   under its own name, and `Chart.show(c)` calls it. *)
                && not (Llvm_ctx.is_repl_prior_fn name) ->
              (* `to_string` is a universal formatter that is SEMANTICALLY
                 identical to `show` on any type with a Show impl (verified: the
                 interpreter's `to_string` and `show` produce byte-identical
                 output, and for primitives Show$T.show delegates to the very
                 same *_to_string C helper).  But compiled `to_string` was a
                 codegen builtin that fell through to the generic
                 `march_value_to_string` for non-primitives → `#<tag:N>` garbage.
                 Route it through the Show dispatch so a container/ADT gets its
                 real `Show$T.show`, exactly as `println` already does.  If no
                 Show impl resolves (a Show-less type), fall through to the old
                 `to_string` builtin — no regression. *)
              (* [Ast.interp_to_string]: an interpolation hole's callee. *)
              let dispatch_name =
                if name = "to_string" || name = March_ast.Ast.interp_to_string
                then "show" else name in
              (match resolve_iface_method env dispatch_name (Typecheck.span_of_expr first_arg) with
               | Some mangled_name -> Ast.EVar { txt = mangled_name; span = fn_span }
               | None -> f_expr)
            | _ -> f_expr))
      | _ -> f_expr
    in
    (* `Show$String.show` is the synthesized IDENTITY on String (emitted by
       [emit_builtin_impls] below: `fn x -> x`, because a string already IS
       its own representation).  Emitting the call and letting a later pass
       remove it is NOT free: Perceus runs first, sees a real owned-argument
       call, and brackets it with an inc_rc/dec_rc pair; the opt loop that
       inlines the identity away runs afterwards and leaves the pair behind.
       Every string interpolation lowers `"${s}"` to `to_string(s)`, which
       dispatches here, so that leftover atomic pair was charged to every
       interpolated String operand in every March program.  Elide the call at
       the source instead — then Perceus never sees a call to bracket. *)
    begin match resolved_f, args with
    | Ast.EVar { txt = "Show$String.show"; _ }, [ arg ] -> lower_expr env arg
    | _ ->
    lower_to_atom_k env resolved_f (fun f_atom ->
      lower_atoms_k env args (fun arg_atoms ->
        let f_var = match f_atom with
          | Tir.AVar v -> v
          | Tir.ADefRef did ->
            { v_name = did.Tir.did_name; v_ty = unknown_ty; v_lin = Tir.Unr }
          | Tir.ALit _ ->
            { v_name = "<lit>"; v_ty = unknown_ty; v_lin = Tir.Unr }
        in
        (* Special case: own(pid, value) → register_resource + drop closure.
           Transforms own(pid, value : TypeName) into:
             let $own_dropN = fn _ -> Drop$TypeName.drop(value) in
             register_resource(pid, "drop_TypeName", $own_dropN)
           This keeps the Drop impl alive through the mono pass and wires
           the cleanup callback into the actor's kill/crash path.
           Only for the BUILTIN: a user `fn own(a, b)` in this module shadows
           it (the typechecker already bound the call to the user's fn), and
           rewriting that call produced a `Drop$<Type>.drop` reference that
           does not exist -- a link error naming nothing the user wrote
           (specs/progress/2026-09-14-user-fn-named-own-miscompiled-as-resource-builtin.md). *)
        if f_var.v_name = "own" && List.length arg_atoms = 2
           && not (Hashtbl.mem !Lower_state._current_module_fns "own")
           && not (Lower_state.is_local_binding "own") then
          let pid_atom   = List.nth arg_atoms 0 in
          let value_atom = List.nth arg_atoms 1 in
          let value_ty = match value_atom with
            | Tir.AVar v -> v.Tir.v_ty
            | _ -> Tir.TVar "_"
          in
          let type_name = match value_ty with
            | Tir.TCon (n, _) -> n
            | _ -> ""
          in
          if type_name = "" then Tir.EApp (f_var, arg_atoms)
          else
            let drop_fn_name = Printf.sprintf "Drop$%s.drop" type_name in
            let lam_name     =
              Lower_state.fresh_nested_name
                ~host:(Lower_state.current_host ~mod_prefix:env.mod_prefix ()) "own_drop" in
            let drop_var  = { Tir.v_name = drop_fn_name;
                              v_ty = Tir.TFn ([value_ty], Tir.TUnit);
                              v_lin = Tir.Unr } in
            let dummy_param = { Tir.v_name = "$_"; v_ty = Tir.TUnit; v_lin = Tir.Unr } in
            let drop_body   = Tir.EApp (drop_var, [value_atom]) in
            let lam_fn : Tir.fn_def = {
              fn_name   = lam_name;
              fn_params = [dummy_param];
              fn_ret_ty = Tir.TUnit;
              fn_body   = drop_body;
              (* Synthesized `own(...)` drop-callback lambda — same
                 ELetRec([fn], AVar fn) shape defun lifts to FnApply. *)
              fn_kind   = Tir.FnLambda;
            } in
            let lam_ty  = Tir.TFn ([Tir.TUnit], Tir.TUnit) in
            let lam_var = { Tir.v_name = lam_name; v_ty = lam_ty; v_lin = Tir.Unr } in
            (* Bind the closure to a fresh variable so defun can see the
               canonical ELetRec([fn], EAtom(AVar fn)) → closure alloc pattern. *)
            let clo_var = fresh_var lam_ty in
            let name_atom = Tir.ALit (March_ast.Ast.LitString ("drop_" ^ type_name)) in
            let reg_var   = { Tir.v_name = "register_resource";
                              v_ty = Tir.TFn ([Tir.TVar "_"; Tir.TString; lam_ty], Tir.TUnit);
                              v_lin = Tir.Unr } in
            Tir.ELet (clo_var,
              Tir.ELetRec ([lam_fn], Tir.EAtom (Tir.AVar lam_var)),
              Tir.EApp (reg_var, [pid_atom; name_atom; Tir.AVar clo_var]))
        else
          Tir.EApp (f_var, arg_atoms)))
    end

  (* --- Constructor application (CPS for args) --- *)
  (* Embed the parent type name in the TCon key so that different ADTs with
     the same constructor name (e.g. List.Cons vs Tree.Cons) produce distinct
     keys in the emitter's ctor_info table.  The span carries the inferred
     result type from the typechecker; when it is TCon(type_name, _) we use
     "type_name.ctor_name" as the key, otherwise fall back to the bare name. *)
  | Ast.ECon ({ txt = written; _ }, args, span) ->
    let tag = Lower_state.absolute_ctor_name env written
        ~type_name:(match ty_of_span env span with Tir.TCon (n, _) -> Some n | _ -> None) in
    lower_atoms_k env args (fun arg_atoms ->
      (* The reference itself may be module- or type-qualified
         ("AeLib.AeWrap", "Expr.Col"); keep only the final segment so the key
         stays in the "TypeName.CtorName" format ctor_entry resolves against.
         Embedding the raw qualified tag produced keys like
         "AeShape.AeLib.AeWrap" that matched nothing — the allocation then
         silently defaulted to tag 0. *)
      let short_tag = match String.rindex_opt tag '.' with
        | Some i -> String.sub tag (i + 1) (String.length tag - i - 1)
        | None -> tag
      in
      (* Collision-conditional module qualification (Task 3 of
         docs/superpowers/plans/2026-07-21-ctor-module-identity.md): a
         same-short-name type declared by >= 2 modules stays a BARE
         [TCon(type_name, _)] in the static [Tir.ty] (the whole plan's
         "TCon stays bare" invariant — see [Collision_set]'s module doc),
         so bare `type_name ^ "." ^ short_tag` collapses two different
         modules' identically-named constructors (e.g. both declaring a
         nullary `Shared`) onto ONE ctor_info key at codegen time —
         whichever [TDVariant] registers last silently wins for BOTH
         constructions. Qualifying by [env.mod_prefix] (the LEXICAL
         enclosing module of THIS construction) produces the same
         qualified key [build_ctor_info] (llvm_toplevel.ml) already
         computes from [tm_types]' module-qualified type names — so the
         two agree without a second collision-set computation. Gated on
         membership in the NARROW [Lower_state.shared_ctor_collision_tbl]
         (Task 5.5 — public, impl-bearing collisions only), NOT the broad
         [Collision_set.is_colliding]: a stdlib structural-interop [ptype]
         (e.g. two [ptype Seq(a) = Seq(a)] declarations relied on for a
         cross-module hand-off) collides by [Collision_set]'s measure but must
         NOT be qualified — its construction and consuming pattern must both
         stay bare so they agree via [ctor_entry]'s suffix resolver. A
         non-colliding (or non-public / impl-less colliding) type's key is
         unconditionally the old bare form, so ordinary programs are
         byte-identical. The [env.mod_prefix <> ""] half of the gate stays. *)
      let ctor_key = match ty_of_span env span with
        | Tir.TCon (type_name, _) ->
          (match Lower_state.reserved_monitor_ctor_key
                   ~module_prefix:env.mod_prefix ~source_tag:tag
                   ~type_name:(Some type_name) ~ctor_name:short_tag with
           | Some key -> key
           | None ->
             (* Qualifier-carrying construction of a narrow-collision ctor:
                the pattern-side counterpart (lower_match.ml's qualified-tag
                branch) re-expands a written module qualifier (`Ast.Asc`)
                into the 3-segment "Mod.Type.Ctor" key when
                [shared_ctor_collision_type] resolves it.  Without the same
                re-expansion here, the construction keyed bare
                ("SortDir.Asc") while the pattern keyed qualified
                ("Ast.SortDir.Asc"); codegen's [ctor_entry] suffix scan then
                resolved the bare construction against whichever colliding
                type registered first (stdlib DataFrame.SortDir.Asc, tag
                33554493) while the match switch tested the pattern's tag
                (Ast.SortDir.Asc, 33554516) — every qualified construction
                of a collision ctor failed open to the match's default arm
                at runtime (depot ORDER BY/GROUP BY, 2026-08-20). *)
             let qualified_collision_key =
               match String.rindex_opt tag '.' with
               | None -> None
               | Some i ->
                 let qual = String.sub tag 0 (i + 1) in
                 (match Lower_state.shared_ctor_collision_type qual short_tag with
                  | Some _ -> Some (qual ^ type_name ^ "." ^ short_tag)
                  | None -> None)
             in
             (match qualified_collision_key with
              | Some key -> key
              | None ->
                if env.mod_prefix <> ""
                   && Lower_state.shared_ctor_collision_type env.mod_prefix short_tag <> None
                then env.mod_prefix ^ type_name ^ "." ^ short_tag
                else
                  (* A module's OWN type shadowed by a bare-named twin (the
                     entry module's `type Tree` vs stdlib OrderedMap.Tree):
                     key it by the declaring module, as the match side does.
                     See [Lower_state.own_module_ctor_key]. *)
                  let written_module =
                    match String.rindex_opt tag '.' with
                    | Some i when not (String.equal tag (type_name ^ "." ^ short_tag)) ->
                      Some (String.sub tag 0 (i + 1))
                    | _ -> None
                  in
                  (match Lower_state.own_module_ctor_key ?prefix:written_module
                           env type_name short_tag with
                   | Some key -> key
                   | None -> type_name ^ "." ^ short_tag)))
        | _ -> short_tag
      in
      (* For a NULLARY constructor (e.g. [None]) thread the enclosing type's
         parameters into the EAlloc so codegen can decide the value's
         representation — a niche-shaped type applied to a niche-UNSAFE payload
         (e.g. Option(Option(_))) must box its nullary ctor rather than emit a
         raw-0 niche, to stay consistent with the boxed non-nullary ctor and the
         match's Boxed strategy.  Non-nullary ctors get the payload type from
         their arguments, so this is only needed when there are none. *)
      let ctor_params = match ty_of_span env span, arg_atoms with
        | Tir.TCon (_, params), [] -> params
        | _ -> []
      in
      (* A call constructor ([Lower_state.is_call_request]) is allocated
         with one extra leading field, the reply channel's slot: the
         handler's first parameter.  It holds 0 until Actor.call
         (march_actor_call_req) stores the reply-ref there. *)
      let arg_atoms =
        if Lower_state.is_call_request env span
        then Tir.ALit (March_ast.Ast.LitInt 0) :: arg_atoms else arg_atoms in
      Tir.EAlloc (Tir.TCon (ctor_key, ctor_params), arg_atoms))

  (* --- Lambda → ELetRec with a single fn_def --- *)
  | Ast.ELam (params, body, lam_span) ->
    let fn_name =
      Lower_state.fresh_nested_name
        ~host:(Lower_state.current_host ~mod_prefix:env.mod_prefix ()) "lam" in
    if Lower_state.at_module_level () then
      Hashtbl.replace Lower_state._module_init_lambdas fn_name ();
    Provenance.note_span fn_name lam_span;
    (* Extract param types from the lambda's inferred type when no annotation. *)
    let lam_ty = ty_of_span env lam_span in
    let inferred_param_tys = match lam_ty with
      | Tir.TFn (ps, _) -> ps
      | _ -> List.map (fun _ -> unknown_ty) params
    in
    let params' = List.mapi (fun i (p : Ast.param) ->
        { Tir.v_name = p.param_name.txt;
          v_ty = (match p.param_ty, List.nth_opt inferred_param_tys i with
                  (* A record type alias ([p : Pt]) lowers syntactically to
                     [TCon "Pt"], which no RC pass recognises as a record:
                     field reads dup the whole record and the owned-aggregate
                     parameter drop never fires, leaking the record and its
                     fields once per call.  The typechecker has already
                     expanded the alias. *)
                  | Some t, Some (Tir.TRecord _ as inferred) ->
                    (match lower_ty t with
                     | Tir.TCon _ -> inferred
                     | lowered -> lowered)
                  | Some t, _ -> lower_ty t
                  | None, inferred -> Option.value inferred ~default:unknown_ty);
          v_lin = lower_linearity p.param_lin }
      ) params in
    (* Lambda parameters take precedence over any outer function parameters
       with the same name in _fn_param_types.  Without this, a lambda
         fn b -> if b do 1 else 0 end
       defined inside a function that has a parameter named 'b' would have
       its body lowered with the OUTER function's type for 'b', not the
       lambda's own 'b' type (e.g. Bool vs ColumnBuilder).
       We save the displaced entries and restore them after the body. *)
    let saved_lam_params : (string * Tir.ty option) list =
      List.map (fun (v : Tir.var) ->
        (v.v_name, Hashtbl.find_opt _fn_param_types v.v_name)
      ) params'
    in
    List.iter (fun (v : Tir.var) ->
      match v.v_ty with
      | Tir.TVar "_" ->
        (* Unknown lambda param type — remove outer entry so body falls back
           to ty_of_span rather than inheriting a possibly-wrong outer type. *)
        Hashtbl.remove _fn_param_types v.v_name
      | _ ->
        Hashtbl.replace _fn_param_types v.v_name v.v_ty
    ) params';
    (* Every param also shadows import aliases for the body, whether or not it
       carried a usable type above: the [TVar "_"] arm removes the name from
       _fn_param_types, which would otherwise let [resolve_use_alias] rewrite a
       reference to it into some imported module's same-named fn. *)
    let body' =
      Lower_state.with_scope_locals
        (List.map (fun (v : Tir.var) -> v.Tir.v_name) params')
        (fun () -> Lower_state.with_host fn_name (fun () -> lower_expr env body))
    in
    List.iter (fun (name, saved) ->
      match saved with
      | Some ty -> Hashtbl.replace _fn_param_types name ty
      | None    -> Hashtbl.remove _fn_param_types name
    ) saved_lam_params;
    (* Try to get the return type from the lambda body's span first.
       When that span isn't in the type_map (e.g. desugared lambdas passed to
       builtins), fall back to the lambda's own inferred type (lam_ty) which
       the typechecker does annotate.  Without this fallback a lambda such as
         fn conn -> run_pipeline(conn, plugs)
       would get fn_ret_ty = TVar "_" → void LLVM return → result silently
       dropped → NULL returned to the caller. *)
    let ret_ty =
      let from_body = ty_of_expr env body in
      match from_body with
      | Tir.TVar "_" ->
        (match lam_ty with
         | Tir.TFn (_, r) -> r
         | _ -> from_body)
      | _ -> from_body
    in
    let fn : Tir.fn_def = {
      fn_name; fn_params = params'; fn_ret_ty = ret_ty; fn_body = body';
      fn_kind = Tir.FnLambda;  (* `ELam` — anonymous lambda *)
    } in
    let fn_var : Tir.var = {
      v_name = fn_name;
      v_ty = Tir.TFn (List.map (fun v -> v.Tir.v_ty) params', ret_ty);
      v_lin = Tir.Unr
    } in
    Tir.ELetRec ([fn], Tir.EAtom (Tir.AVar fn_var))

  (* --- Match → ECase (CPS for scrutinee) --- *)
  | Ast.EMatch (scrut, branches, _) ->
    lower_to_atom_k env scrut (fun scrut_atom ->
      Lower_match.lower_match env scrut_atom branches)

  (* --- Annotations: lower the inner expr --- *)
  | Ast.EAnnot (e, _, _) -> lower_expr env e

  (* --- Atoms (the :tag syntax) --- *)
  | Ast.EAtom (a, [], _) -> Tir.EAtom (Tir.ALit (Ast.LitAtom a))
  | Ast.EAtom (a, args, _) ->
    (* A payload atom is a heap cell: see [Tir_names.atom_cell_ctor] for its
       layout (name hash, metadata, then the payload). *)
    lower_atoms_k env args (fun arg_atoms ->
      Tir.EAlloc (Tir.TCon (Tir_names.atom_cell_ctor, []),
                  Tir.ALit (Ast.LitAtom a)
                  :: Tir.ALit (Ast.LitInt (List.length arg_atoms))
                  :: arg_atoms))

  (* --- Holes --- *)
  | Ast.EHole (name, _) ->
    let label = match name with Some n -> n.txt | None -> "?" in
    Tir.EAtom (Tir.ALit (Ast.LitAtom ("hole_" ^ label)))

  (* --- Pipe should be desugared already --- *)
  | Ast.EPipe _ -> failwith "TIR lower: EPipe should have been desugared"

  | Ast.EResultRef _ -> failwith "TIR lower: EResultRef is REPL-only and should be substituted before lowering"

  | Ast.EDbg (None, _) ->
    (* dbg() with no argument: compile to unit in compiled mode *)
    Tir.EAtom (Tir.ALit (Ast.LitAtom "unit"))
  | Ast.EDbg (Some inner, _) ->
    (* dbg(expr): compile to just the expression (strip the debug wrapper) *)
    lower_expr env inner

  (* --- Send/Spawn (CPS for args) --- *)
  | Ast.ESend (cap, msg, _) ->
    lower_to_atom_k env cap (fun cap' ->
      lower_to_atom_k env msg (fun msg' ->
        let send_var : Tir.var = {
          v_name = "send";
          v_ty = Tir.TFn ([Tir.TPtr Tir.TUnit; Tir.TPtr Tir.TUnit],
                           Tir.TCon ("Option", [Tir.TUnit]));
          v_lin = Tir.Unr } in
        Tir.EApp (send_var, [cap'; msg'])))

  (* Actor names are upper-case identifiers, parsed as ECon.  Its args, if
     any, are the actor's `init` arguments (D24; see ast.ml's ESpawn).
     Lower spawn(ActorName, a, b) → call to ActorName_spawn(a, b) *)
  | Ast.ESpawn ((Ast.ECon ({ txt = actor_ref; _ }, _, _) | Ast.EVar { txt = actor_ref; _ }), _) ->
    (* [actor_ref] is qualified when spawning a nested actor from outside its
       module ([spawn(Inner.Box)]); the glue and the mailbox table use the
       declared bare name. *)
    let actor_name = Tir_names.actor_decl_name actor_ref in
    let init_args = match e with
      | Ast.ESpawn (Ast.ECon (_, args, _), _) -> args
      | _ -> [] in
    lower_atoms_k env init_args (fun init_atoms ->
    let spawn_fn : Tir.var = {
      v_name = Tir_names.actor_spawn_fn_name actor_name;
      v_ty = Tir.TPtr Tir.TUnit;
      v_lin = Tir.Unr
    } in
    let march_spawn : Tir.var = {
      v_name = "spawn";
      v_ty = Tir.TPtr Tir.TUnit;
      v_lin = Tir.Unr
    } in
    let raw_var : Tir.var = {
      v_name = "$raw_actor";
      v_ty = Tir.TPtr Tir.TUnit;
      v_lin = Tir.Unr
    } in
    (match Hashtbl.find_opt Lower_state._actor_mailboxes actor_name with
     | None ->
       Tir.ELet (raw_var, Tir.EApp (spawn_fn, init_atoms),
                 Tir.EApp (march_spawn, [Tir.AVar raw_var]))
     | Some (limit, policy) ->
       (* `mailbox N policy` on the declaration: bind the limit right after
          the spawn, once per spawn site, so no caller has to remember
          Actor.set_queue_limit. *)
       let pid_var : Tir.var = { v_name = fresh_name "spawned"; v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr } in
       let set_var : Tir.var = {
         v_name = "actor_set_mailbox_limit";
         v_ty = Tir.TFn ([Tir.TPtr Tir.TUnit; Tir.TInt; Tir.TInt], Tir.TUnit);
         v_lin = Tir.Unr } in
       let unit_var : Tir.var = { v_name = fresh_name "mbox_set"; v_ty = Tir.TUnit; v_lin = Tir.Unr } in
       Tir.ELet (raw_var, Tir.EApp (spawn_fn, init_atoms),
         Tir.ELet (pid_var, Tir.EApp (march_spawn, [Tir.AVar raw_var]),
           Tir.ELet (unit_var,
             Tir.EApp (set_var, [Tir.AVar pid_var; Tir.ALit (Ast.LitInt limit); Tir.ALit (Ast.LitInt policy)]),
             Tir.EAtom (Tir.AVar pid_var))))))

  | Ast.ESpawn _ ->
    failwith "TIR lower: ESpawn argument must be a plain actor name"

  (* --- Local named recursive fn → ELetRec with a single fn_def ---
     fn go(params) : ret do body end  is like ELam but the fn knows its own name,
     enabling recursion.  Defun lifts it and computes free-variable captures. *)
  | Ast.ELetFn (name, params, ret_ty_ann, body, _) ->
    let fn_name = name.Ast.txt in
    Provenance.note_local fn_name name.Ast.span;
    let params' = List.map (fun (p : Ast.param) ->
        { Tir.v_name = p.param_name.txt;
          v_ty = (match p.param_ty with Some t -> lower_ty t
                  | None -> ty_of_span env p.param_name.span);
          v_lin = lower_linearity p.param_lin }
      ) params in
    let ret_ty_pre = match ret_ty_ann with Some t -> lower_ty t | None -> unknown_ty in
    let param_tys' = List.map (fun v -> v.Tir.v_ty) params' in
    let saved_fn = Hashtbl.find_opt _fn_param_types fn_name in
    Hashtbl.replace _fn_param_types fn_name (Tir.TFn (param_tys', ret_ty_pre));
    (* The params shadow import aliases inside the body.  Unlike [ELam] above
       this path never registered them anywhere, so a param whose name matched
       an imported fn (depot's `fn go(i, acc)` vs stdlib's [Logger.i]) was
       resolved to that fn's address instead of the parameter. *)
    let body' =
      Lower_state.with_scope_locals
        (List.map (fun (v : Tir.var) -> v.Tir.v_name) params')
        (fun () -> lower_expr env body)
    in
    (match saved_fn with
     | Some t -> Hashtbl.replace _fn_param_types fn_name t
     | None -> Hashtbl.remove _fn_param_types fn_name);
    let ret_ty = match ret_ty_ann with Some t -> lower_ty t | None -> ty_of_expr env body in
    let fn : Tir.fn_def = {
      fn_name; fn_params = params'; fn_ret_ty = ret_ty; fn_body = body';
      fn_kind = Tir.FnLambda;  (* `ELetFn` — named local recursive fn *)
    } in
    let fn_var : Tir.var = {
      v_name = fn_name;
      v_ty = Tir.TFn (param_tys', ret_ty);
      v_lin = Tir.Unr
    } in
    Tir.ELetRec ([fn], Tir.EAtom (Tir.AVar fn_var))

  (* --- let? p = e; cont  →  match e do Ok(p) -> cont | Err($e) -> Err($e) end --- *)
  | Ast.ELetQ (p, result_expr, cont, _) ->
    let dsp = Ast.dummy_span in
    let err_var : Ast.name = { txt = "$letq_err"; span = dsp } in
    let ok_branch : Ast.branch = {
      branch_pat   = Ast.PatCon ({ txt = "Ok";  span = dsp }, [p]);
      branch_guard = None;
      branch_body  = cont;
    } in
    let err_branch : Ast.branch = {
      branch_pat   = Ast.PatCon ({ txt = "Err"; span = dsp }, [Ast.PatVar err_var]);
      branch_guard = None;
      branch_body  = Ast.ECon ({ txt = "Err"; span = dsp }, [Ast.EVar err_var], dsp);
    } in
    lower_expr env (Ast.EMatch (result_expr, [ok_branch; err_branch], dsp))

  (* --- let* p = e; cont  →  M.flat_map(e, fn $tmp -> match $tmp do p -> cont end end)
     where M is e's head type constructor (Option, Result, a user type, ...).
     Unlike ELetQ (hardwired to Result's two ctors, so it can build the
     exhaustive match directly), ELetStar has no fixed shape to match on --
     it must go through the SAME `M.flat_map` call an ordinary qualified
     call would make, so this constructs that call and re-enters
     [lower_expr] on it, exactly as ELetQ re-enters on its synthesized
     EMatch above. `M` is resolved from [result_expr]'s type, already
     pinned by typecheck (which validated `M.flat_map` exists and has the
     right shape) and available here via [ty_of_expr]/[env.type_map]. *)
  | Ast.ELetStar (p, result_expr, cont, sp) ->
    let callee_sp, callback_sp, param_sp = Ast.let_star_spans sp in
    let head_name = match ty_of_expr env result_expr with
      | Tir.TCon (name, _) -> name
      | _ ->
        failwith (Printf.sprintf
          "lower_expr: let* at %s:%d could not determine its right-hand \
           side's type constructor (should have been caught by typecheck)"
          sp.Ast.file sp.Ast.start_line)
    in
    let tmp : Ast.name = { txt = "$letstar_tmp"; span = param_sp } in
    let match_branch : Ast.branch = {
      branch_pat   = p;
      branch_guard = None;
      branch_body  = cont;
    } in
    let callback = Ast.ELam (
        [ { Ast.param_name = tmp; param_ty = None; param_lin = Ast.Unrestricted } ],
        Ast.EMatch (Ast.EVar tmp, [match_branch], sp),
        callback_sp)
    in
    let flat_map_call =
      Ast.EApp (
        Ast.EVar { txt = head_name ^ ".flat_map"; span = callee_sp },
        [ result_expr; callback ],
        sp)
    in
    lower_expr env flat_map_call

  (* --- Proof hints: erased before lowering ([Lemma_erase]); kept total. --- *)
  | Ast.EProof (Ast.PWithFuel (_, _, body), sp) -> lower_expr env (Ast.EBlock (body, sp))
  | Ast.EProof (_, sp) -> lower_expr env (Ast.ETuple ([], sp))

  (* --- Assert: a failed assertion panics with a rendered report --- *)
  | Ast.EAssert (inner, _) ->
    (* The report (lib/errors/test_report.ml) is the interpreter's, byte for
       byte: its header (the source line and caret) is rendered here, at
       compile time, and passed to `__assert_fail` (march_assert_fail in
       runtime/march_runtime.c) as a string constant together with the
       operator, both sides' source text and whether each side is a String
       (which the runtime quotes).  For a comparison the two operands are
       bound once, compared with the same operator (same dispatch, same
       spans), and only on failure printed with `to_string`.
         meta = header \x1f op \x1f left source \x1f right source \x1f flags *)
    let module R = March_errors.Test_report in
    let inner_sp = Typecheck.span_of_expr inner in
    let fail_var : Tir.var = {
      v_name = "__assert_fail";
      v_ty = Tir.TFn ([Tir.TString; Tir.TString; Tir.TString], Tir.TUnit);
      v_lin = Tir.Unr } in
    let unit_v = Tir.EAtom (Tir.ALit (Ast.LitAtom "unit")) in
    let src e = R.operand_source ~span:(Typecheck.span_of_expr e) e in
    let check cond_atom on_fail =
      Tir.ECase (cond_atom,
        [{ br_tag = Tir_names.synthetic_true_tag; br_vars = []; br_body = unit_v }],
        Some on_fail) in
    (match inner with
     | Ast.EApp (Ast.EVar op, [lhs; rhs], app_sp)
       when List.mem op.txt R.comparison_ops
            && not (Lower_state.is_local_binding op.txt) ->
       let ty_l = ty_of_expr env lhs and ty_r = ty_of_expr env rhs in
       let vl = fresh_var ty_l and vr = fresh_var ty_r in
       let is_str = function
         | Tir.TString | Tir.TCon ("String", []) -> true | _ -> false in
       let meta = String.concat "\x1f"
           [ R.assert_header ~span:inner_sp ~op:op.txt; op.txt; src lhs; src rhs;
             (if is_str ty_l then "q" else "-") ^ (if is_str ty_r then "q" else "-") ] in
       let operand (v : Tir.var) e =
         Ast.EVar { txt = v.Tir.v_name; span = Typecheck.span_of_expr e } in
       let cond = Ast.EApp (Ast.EVar op, [operand vl lhs; operand vr rhs], app_sp) in
       let rhs_l = lower_expr env lhs in
       let rhs_r = lower_expr env rhs in
       (* The two temps are locals while the comparison is lowered, so it
          reads them with their operands' types (the [EBlock] let rule's
          registration, the same table). *)
       Hashtbl.replace _fn_param_types vl.Tir.v_name ty_l;
       Hashtbl.replace _fn_param_types vr.Tir.v_name ty_r;
       let body =
         Fun.protect ~finally:(fun () ->
             Hashtbl.remove _fn_param_types vl.Tir.v_name;
             Hashtbl.remove _fn_param_types vr.Tir.v_name)
           (fun () ->
              lower_to_atom_k env cond (fun c ->
                let show (v : Tir.var) =
                  if is_str v.Tir.v_ty then Tir.EAtom (Tir.AVar v)
                  else
                    Tir.EApp ({ Tir.v_name = "to_string";
                                v_ty = Tir.TFn ([v.Tir.v_ty], Tir.TString);
                                v_lin = Tir.Unr }, [Tir.AVar v]) in
                let sl = fresh_var Tir.TString and sr = fresh_var Tir.TString in
                check c
                  (Tir.ELet (sl, show vl,
                   Tir.ELet (sr, show vr,
                     Tir.EApp (fail_var, [Tir.ALit (Ast.LitString meta);
                                          Tir.AVar sl; Tir.AVar sr]))))))
       in
       Tir.ELet (vl, rhs_l, Tir.ELet (vr, rhs_r, body))
     | _ ->
       let meta = String.concat "\x1f" [ R.assert_header ~span:inner_sp ~op:""; "" ] in
       lower_to_atom_k env inner (fun c ->
         check c (Tir.EApp (fail_var, [Tir.ALit (Ast.LitString meta);
                                       Tir.ALit (Ast.LitString "");
                                       Tir.ALit (Ast.LitString "")]))))

  | Ast.ESigil _ ->
    failwith "lower_expr: ESigil should be desugared before lowering"
  | Ast.ERefineMsg _ ->
    failwith "lower_expr: ERefineMsg only occurs in a refinement predicate, never lowered"

(** Install this file's [lower_expr] into [Lower_match]'s forward ref.
    Breaks the [lower.ml] <-> [Lower_match] mutual-recursion cycle (see
    [Lower_match]'s module doc): [lower_expr]'s [EBlock]/[ELet] and
    [EMatch] arms above call [Lower_match.collect_pat_names] /
    [Lower_match.lower_match] directly (forward calls, fine at compile
    time since [Lower_match] is an earlier compilation unit); the reverse
    edge ([lower_branch_body_with_pat] and the guarded-match path in
    [lower_match] calling back into THIS [lower_expr]) has to go through
    this ref instead, since [Lower_match] cannot name [Lower.lower_expr]
    directly without creating a real dependency cycle. Set exactly once at
    module-load time — the same idiom as [_ensure_module_lowered] below. *)
let () = Lower_match.install_lower_expr lower_expr
