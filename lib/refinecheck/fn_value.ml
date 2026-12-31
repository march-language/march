(** Function values in lemmas
    (specs/progress/2026-12-30-lemmas-over-functions.md).

    A lemma may take a function: `cmp : a -> a -> Bool` stands for any total,
    pure function of that type.  In the logic a function is a value of the
    datatype [$Fn(a, b)], and [apply(f, x)] is an uninterpreted symbol: the
    checker knows that one function gives equal results at equal arguments,
    and nothing else.  `cmp(x, y)` and `let f = cmp(x)`, `f(y)` are both
    [apply(apply(cmp, x), y)].

    This module is the source half: before the analysis runs, each call of a
    function parameter inside a lemma (its theorem, its parameters'
    refinements, its body) becomes a call of [$apply] with the function as its
    first argument.  Every later pass then sees an ordinary call, and a
    theorem instantiated at another function has it substituted like any other
    argument.

    Only lemmas are rewritten.  A function parameter of a program function may
    read a clock, print or panic, so two calls of it need not agree, and
    nothing here may give one a meaning. *)

module A = March_ast.Ast

let apply_name = "$apply"

let rec is_arrow (t : A.ty) =
  match t with A.TyArrow _ -> true | A.TyLinear (_, b) | A.TyRefine (b, _, _) -> is_arrow b | _ -> false

(** The names of [fd]'s function parameters, in a lemma the ordinary proof
    walk checks ([@[symbolic]] and [@[by_reduction]] have engines of their
    own). *)
let fn_params (fd : A.fn_def) : string list =
  let has a = List.mem a fd.A.fn_attrs in
  if (not (has "lemma")) || has "symbolic" || has "by_reduction" then []
  else
    match fd.A.fn_clauses with
    | [ c ] ->
      List.filter_map
        (function
          | A.FPNamed { A.param_name; param_ty = Some t; _ } when is_arrow t -> Some param_name.A.txt
          | _ -> None)
        c.A.fc_params
    | _ -> []

(** Every call span the rewrite gave to [$apply], and every span of a lemma
    that takes a function: the calls of other functions there may name one
    that takes functions. *)
let apply_spans : (A.span, unit) Hashtbl.t = Hashtbl.create 64

let lemma_calls : (A.span, unit) Hashtbl.t = Hashtbl.create 64

let reset () =
  Hashtbl.reset apply_spans;
  Hashtbl.reset lemma_calls

(* The span of `cmp(x` in `cmp(x, y)`: no expression of the program has it. *)
let upto (sp : A.span) (x : A.span) : A.span = { sp with A.end_line = x.A.end_line; end_col = x.A.end_col }

(* [f] over the immediate sub-expressions of the forms a lemma's body and a
   predicate can hold.  A form not listed is left as it is: a call of a
   function parameter inside one stays a call through a value, which the
   lemma rules refuse. *)
let map (f : A.expr -> A.expr) (e : A.expr) : A.expr =
  let fs = List.map f in
  match e with
  | A.EApp (h, args, sp) -> A.EApp (f h, fs args, sp)
  | A.ECon (c, args, sp) -> A.ECon (c, fs args, sp)
  | A.ETuple (xs, sp) -> A.ETuple (fs xs, sp)
  | A.EBlock (xs, sp) -> A.EBlock (fs xs, sp)
  | A.ELet (b, sp) -> A.ELet ({ b with A.bind_expr = f b.A.bind_expr }, sp)
  | A.EMatch (s, brs, sp) ->
    A.EMatch
      ( f s,
        List.map
          (fun (br : A.branch) ->
            { br with A.branch_guard = Option.map f br.A.branch_guard; branch_body = f br.A.branch_body })
          brs,
        sp )
  | A.EIf (c, a, b, sp) -> A.EIf (f c, f a, f b, sp)
  | A.ECond (arms, sp) -> A.ECond (List.map (fun (c, b) -> (f c, f b)) arms, sp)
  | A.ERecord (xs, sp) -> A.ERecord (List.map (fun (n, x) -> (n, f x)) xs, sp)
  | A.ERecordUpdate (r, xs, sp) -> A.ERecordUpdate (f r, List.map (fun (n, x) -> (n, f x)) xs, sp)
  | A.EField (r, n, sp) -> A.EField (f r, n, sp)
  | A.EAnnot (x, t, sp) -> A.EAnnot (f x, t, sp)
  | A.EAssert (x, sp) -> A.EAssert (f x, sp)
  | A.ERefineMsg (x, m, sp) -> A.ERefineMsg (f x, m, sp)
  | A.ELam (ps, b, sp) -> A.ELam (ps, f b, sp)
  | A.EProof (p, sp) ->
    let p =
      match p with
      | A.PAssertBy (g, hs) -> A.PAssertBy (f g, fs hs)
      | A.PExistsBy (g, w) -> A.PExistsBy (f g, f w)
      | A.PWithFuel (g, n, b) -> A.PWithFuel (g, n, fs b)
      | A.PCalc (x, steps) ->
        A.PCalc
          (f x, List.map (fun (c : A.calc_step) -> { c with A.cs_rhs = f c.A.cs_rhs; cs_hint = fs c.A.cs_hint }) steps)
      | A.PReveal _ as p -> p
    in
    A.EProof (p, sp)
  | e -> e

let rewrite_fn (span_of : A.expr -> A.span) (fd : A.fn_def) : A.fn_def =
  match fn_params fd with
  | [] -> fd
  | fns ->
    let rec go (e : A.expr) : A.expr =
      match e with
      | A.EApp (A.EVar f, (_ :: _ as args), sp) when List.mem f.A.txt fns ->
        let args = List.map go args in
        let n = List.length args in
        let _, call =
          List.fold_left
            (fun (i, fn) a ->
              let sp = if i = n then sp else upto sp (span_of a) in
              Hashtbl.replace apply_spans sp ();
              (i + 1, A.EApp (A.EVar { A.txt = apply_name; span = f.A.span }, [ fn; a ], sp)))
            (1, A.EVar f) args
        in
        call
      | A.EApp (_, _, sp) ->
        Hashtbl.replace lemma_calls sp ();
        map go e
      | e -> map go e
    in
    let rec ty (t : A.ty) : A.ty =
      match t with
      | A.TyRefine (b, n, p) -> A.TyRefine (ty b, n, go p)
      | A.TyLinear (l, b) -> A.TyLinear (l, ty b)
      | t -> t
    in
    let clause (c : A.fn_clause) =
      { c with
        A.fc_params =
          List.map
            (function
              | A.FPNamed p -> A.FPNamed { p with A.param_ty = Option.map ty p.A.param_ty }
              | p -> p)
            c.A.fc_params;
        fc_guard = Option.map go c.A.fc_guard;
        fc_body = go c.A.fc_body }
    in
    { fd with A.fn_clauses = List.map clause fd.A.fn_clauses; fn_ret_ty = Option.map ty fd.A.fn_ret_ty }

let rewrite ~span_of (decls : A.decl list) : A.decl list =
  let rec decl (d : A.decl) =
    match d with
    | A.DFn (fd, sp) ->
      let fd' = rewrite_fn span_of fd in
      if fd' == fd then d else A.DFn (fd', sp)
    | A.DMod (n, v, inner, sp) -> A.DMod (n, v, List.map decl inner, sp)
    | d -> d
  in
  List.map decl decls
