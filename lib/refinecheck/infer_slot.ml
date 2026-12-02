(* Refinable slots for inference-lite
   (specs/2026-10-20-refinement-suggest-lite-design.md §1.1-§1.2).

   A slot is one position a refinement could be written at: a parameter, the
   return, an element of a container at either (repeated for nesting), or a
   tuple component on the way there.  The enumerator asks per slot, not per top
   constructor: `List({Int | _ > 0})` HAS a refined element even though its top
   constructor is `List`.  A position already refined is never a candidate —
   the tool proposes contracts, it does not second-guess declared ones. *)

module A = March_ast.Ast
module PI = Precond_infer

(* Outside-in: [Elem p] is the element slot of the container at [p];
   [Tuple (i, p)] is component [i] of the tuple at [p]. *)
type path =
  | Param of string
  | Return
  | Elem of path
  | Arg of int * path
    (* slot [i] of a container of several type arguments (`Map(k, v)`, a
       user `Assoc(k, v)`); a one-argument container keeps [Elem]. *)
  | Tuple of int * path
  | Lambda_param of { line : int; col : int; param : string }

type kind = K1 | K2 | K3 | K4 | K5 | K6 | K7

type slot = {
  fn : string;          (* qualified *)
  fd : A.fn_def;
  path : path;
  base : A.ty;          (* the type AT the slot *)
  kinds : kind list;
}

let kind_name = function
  | K1 -> "k1" | K2 -> "k2" | K3 -> "k3" | K4 -> "k4" | K5 -> "k5" | K6 -> "k6" | K7 -> "k7"

let rec root = function
  | (Param _ | Return | Lambda_param _) as r -> r
  | Elem p | Arg (_, p) | Tuple (_, p) -> root p

let is_container (name : string) : bool =
  name = "List" || name = "Option" || Refine_scope.is_container_type name

let scalar (t : A.ty) : bool =
  match t with
  | A.TyCon ({ A.txt = "Int" | "Float" | "String"; _ }, []) -> true
  | _ -> false

(* A function that carries a contract that is not its body's never gets a
   proposal (§5.3). *)
let excluded (fd : A.fn_def) : bool =
  List.mem "trusted" fd.A.fn_attrs || List.mem "assume" fd.A.fn_attrs

let first_clause (fd : A.fn_def) = match fd.A.fn_clauses with c :: _ -> Some c | [] -> None

(* Slots below a root of type [t] at [p].  [elem_kind] is K3 under a
   parameter, K4 under the return; [rel] adds K5 when the function has another
   parameter a relational predicate could name. *)
let rec walk ~fn ~fd ~elem_kind ~rel (p : path) (t : A.ty) : slot list =
  let mk path base kinds = { fn; fd; path; base; kinds } in
  match t with
  | A.TyRefine _ -> []
  | A.TyLinear (_, t) -> walk ~fn ~fd ~elem_kind ~rel p t
  | A.TyTuple ts -> List.concat (List.mapi (fun i t -> walk ~fn ~fd ~elem_kind ~rel (Tuple (i, p)) t) ts)
  | A.TyCon ({ A.txt = c; _ }, ([ _ ] as args)) when is_container c ->
    List.concat_map
      (fun e ->
        match e with
        | A.TyRefine _ -> []
        | _ when scalar e || (match e with A.TyVar _ -> true | _ -> false) ->
          [ mk (Elem p) e (elem_kind :: (if rel then [ K5 ] else [])) ]
        | _ -> walk ~fn ~fd ~elem_kind ~rel (Elem p) e)
      args
  | A.TyCon ({ A.txt = c; _ }, args) when List.length args >= 2 && is_container c ->
    List.concat
      (List.mapi
         (fun i e ->
           let here = Arg (i, p) in
           match e with
           | A.TyRefine _ -> []
           | _ when scalar e || (match e with A.TyVar _ -> true | _ -> false) ->
             [ mk here e (elem_kind :: (if rel then [ K5 ] else [])) ]
           | _ -> walk ~fn ~fd ~elem_kind ~rel here e)
         args)
  | _ -> []

let root_slots ~fn ~fd ~rel ~scalar_kind ~elem_kind (p : path) (t : A.ty) : slot list =
  match t with
  | A.TyRefine _ -> []
  | _ when scalar t -> [ { fn; fd; path = p; base = t; kinds = scalar_kind :: (if rel then [ K5 ] else []) } ]
  | A.TyCon ({ A.txt = "List"; _ }, [ _ ]) ->
    (* A list parameter/return itself: the `len(_) > 0` family (K1/K2). *)
    { fn; fd; path = p; base = t; kinds = [ scalar_kind ] }
    :: walk ~fn ~fd ~elem_kind ~rel p t
  | _ -> walk ~fn ~fd ~elem_kind ~rel p t

let slots_of_fn ~(fn : string) (fd : A.fn_def) : slot list =
  if excluded fd then []
  else
    match first_clause fd with
    | None -> []
    | Some c ->
      let params = PI.named_params c in
      let rel = List.length params >= 2 in
      let ps =
        List.concat_map
          (fun (n, t) -> root_slots ~fn ~fd ~rel ~scalar_kind:K1 ~elem_kind:K3 (Param n) t)
          params
      in
      let rs =
        match fd.A.fn_ret_ty with
        | Some t -> root_slots ~fn ~fd ~rel:(params <> []) ~scalar_kind:K2 ~elem_kind:K4 Return t
        | None -> []
      in
      ps @ rs

(* ── Re-spelling ─────────────────────────────────────────────────────────── *)

(* The whole annotation at the slot's root, with [pred] written at the slot.
   [None] when some part of the type has no surface rendering here. *)
let rec render ?(at : (path * string) option) (here : path) (t : A.ty) : string option =
  let all xs = if List.mem None xs then None else Some (List.map Option.get xs) in
  match at with
  | Some (target, pred) when target = here ->
    Option.map (fun b -> Printf.sprintf "{%s | %s}" b pred) (render here t)
  | _ -> (
    match t with
    | A.TyCon (n, []) -> Some n.A.txt
    | A.TyVar n -> Some n.A.txt
    | A.TyCon (n, args) ->
      Option.map
        (fun ps -> Printf.sprintf "%s(%s)" n.A.txt (String.concat ", " ps))
        (all
           (match args with
            | [ a ] -> [ render ?at (Elem here) a ]
            | _ -> List.mapi (fun i a -> render ?at (Arg (i, here)) a) args))
    | A.TyTuple ts ->
      Option.map
        (fun ps -> Printf.sprintf "(%s)" (String.concat ", " ps))
        (all (List.mapi (fun i t -> render ?at (Tuple (i, here)) t) ts))
    | A.TyArrow (a, b) -> (
      (* An arrow's two sides are not slot positions of their own here (the
         K6 callback is written as a whole annotation, Task 8). *)
      match render here a with
      | Some a' -> Option.map (fun b' -> Printf.sprintf "%s -> %s" a' b') (render here b)
      | None -> None)
    | A.TyRefine (b, binder, pred) ->
      Option.map
        (fun b' ->
          match binder with
          | None -> Printf.sprintf "{%s | %s}" b' (Refine_scope.pred_str pred)
          | Some n -> Printf.sprintf "{%s : %s | %s}" n.A.txt b' (Refine_scope.pred_str pred))
        (render here b)
    | _ -> None)

let root_ty (s : slot) : A.ty option =
  match root s.path with
  | Return -> s.fd.A.fn_ret_ty
  | Param n -> (
    match first_clause s.fd with
    | Some c -> List.assoc_opt n (PI.named_params c)
    | None -> None)
  | _ -> None

let respell (s : slot) ~(pred : string) : string option =
  match root_ty s with
  | Some t -> render ~at:(s.path, pred) (root s.path) t
  | None -> None

(* ── K6: joint abstract-refinement candidates (design §1.2 row K6) ──────── *)

(* A callback parameter whose codomain is an unrefined `Bool` and whose
   domains are distinct type variables: `f : a -> Bool` (the shape of
   `filter`, `find`, `take_while`, `partition`) or, since the two-argument
   abstract refinements (2026-10-21), the curried `keep : k -> v -> Bool` (an
   `Assoc(k, v)`/`Map(k, v)` filter).  The body is not inspected — the oracle
   decides; this only decides whether probes are spent.  Returns the domain
   variables in order. *)
let k6_callback_vars (t : A.ty) : string list option =
  match t with
  | A.TyArrow (A.TyVar a, A.TyCon ({ A.txt = "Bool"; _ }, [])) -> Some [ a.A.txt ]
  | A.TyArrow (A.TyVar k, A.TyArrow (A.TyVar v, A.TyCon ({ A.txt = "Bool"; _ }, []))) when k.A.txt <> v.A.txt ->
    Some [ k.A.txt; v.A.txt ]
  | _ -> None

type k6_shape = { k6_param : string; k6_callback : string; k6_return : string }

(* The return re-spelled with the abstract refinement, per domain shape.
   One variable [a]: `List(a[p])`, `Option(a[p])`, any other registered
   one-argument container `T(a[p])` (`Deque.Deque`), and the partition
   2-tuples.  Two variables [k; v]: a registered two-argument container whose
   arguments are exactly `k, v` in order, `T(k[p], v[p])` (the multi-arg
   sugar, phase 3). *)
let k6_returns (vars : string list) (ret : A.ty) : string list =
  let is_var a = function A.TyVar v -> v.A.txt = a | _ -> false in
  match vars with
  | [ a ] -> (
    let pa = Printf.sprintf "%s[p]" a and np = Printf.sprintf "{%s | !p(_)}" a in
    match ret with
    | A.TyCon ({ A.txt = c; _ }, [ e ]) when is_var a e && is_container c -> [ Printf.sprintf "%s(%s)" c pa ]
    | A.TyTuple [ A.TyCon ({ A.txt = "List"; _ }, [ e1 ]); A.TyCon ({ A.txt = "List"; _ }, [ e2 ]) ]
      when is_var a e1 && is_var a e2 ->
      [ Printf.sprintf "(List(%s), List(%s))" pa np;
        Printf.sprintf "(List(%s), List(%s))" pa a;
        Printf.sprintf "(List(%s), List(%s))" a np ]
    | _ -> [])
  | [ k; v ] -> (
    match ret with
    | A.TyCon ({ A.txt = c; _ }, [ e1; e2 ]) when is_var k e1 && is_var v e2 && is_container c ->
      [ Printf.sprintf "%s(%s[p], %s[p])" c k v ]
    | _ -> [])
  | _ -> []

let k6_shapes (s : slot) : k6_shape list =
  match s.path, s.fd.A.fn_ret_ty with
  | Param f, Some ret -> (
    match k6_callback_vars s.base with
    | Some vars ->
      let cb = String.concat " -> " vars ^ " -> Bool[p]" in
      List.map (fun r -> { k6_param = f; k6_callback = cb; k6_return = r }) (k6_returns vars ret)
    | None -> [])
  | _ -> []

let k6_slots ~(fn : string) (fd : A.fn_def) : slot list =
  match first_clause fd, fd.A.fn_ret_ty with
  | Some c, Some ret when not (excluded fd) ->
    List.filter_map
      (fun (n, t) ->
        match k6_callback_vars t with
        | Some vars when k6_returns vars ret <> [] -> Some { fn; fd; path = Param n; base = t; kinds = [ K6 ] }
        | _ -> None)
      (PI.named_params c)
  | _ -> []

(* The function with [shape] written into its signature: the signature is
   re-spelled as text and PARSED, so the parser's own sugar (`Bool[p]`,
   `a[p]`) defines the abstract refinement, and the parsed parameter and
   return types are grafted onto the real definition (body untouched).
   [None] when a parameter has no surface rendering or the text does not
   parse. *)
let graft (s : slot) (shape : k6_shape) : A.fn_def option =
  let fd = s.fd in
  match first_clause fd with
  | None -> None
  | Some c -> (
    let params = PI.named_params c in
    let rendered =
      List.map
        (fun (n, t) ->
          if n = shape.k6_param then Some (Printf.sprintf "%s : %s" n shape.k6_callback)
          else Option.map (fun ts -> Printf.sprintf "%s : %s" n ts) (render Return t))
        params
    in
    if List.mem None rendered || List.length params <> List.length c.A.fc_params then None
    else
      let src =
        Printf.sprintf "mod InferK6 do
  fn %s(%s) : %s do 0 end
end
" fd.A.fn_name.A.txt
          (String.concat ", " (List.map Option.get rendered)) shape.k6_return
      in
      match March_parser.Parse.module_of_lexbuf (Lexing.from_string src) with
      | exception _ -> None
      | m -> (
        match m.A.mod_decls with
        | [ A.DFn (g, _) ] -> (
          (* The occurrence sugar `T(k[p], v[p])` of a two-argument definer
             is expanded to its long form by [Refine_check.check_module]'s
             pre-pass; a grafted signature must be expanded the same way. *)
          let g = Refine_abstract.expand_markers_fn g in
          match first_clause g with
          | None -> None
          | Some gc ->
            let tys = PI.named_params gc in
            let upd (p : A.param) =
              match List.assoc_opt p.A.param_name.A.txt tys with
              | Some t -> { p with A.param_ty = Some t }
              | None -> p
            in
            let upd_fp = function
              | A.FPNamed p -> A.FPNamed (upd p)
              | A.FPDefault (p, e) -> A.FPDefault (upd p, e)
              | other -> other
            in
            Some
              { fd with
                A.fn_ret_ty = g.A.fn_ret_ty;
                A.fn_clauses =
                  List.map (fun (c : A.fn_clause) -> { c with A.fc_params = List.map upd_fp c.A.fc_params }) fd.A.fn_clauses })
        | _ -> None))

(* ── K7: fold accumulators (design §1.2 row K7) ──────────────────────────── *)

(* A generic pre-order map over the expression forms a fold call site can sit
   under.  Forms it does not descend into are returned unchanged (a lambda
   hidden there is simply not a candidate). *)
let rec map_expr (f : A.expr -> A.expr option) (e : A.expr) : A.expr =
  match f e with
  | Some e' -> e'
  | None -> (
    let go = map_expr f in
    match e with
    | A.EApp (h, xs, sp) -> A.EApp (go h, List.map go xs, sp)
    | A.EBlock (es, sp) -> A.EBlock (List.map go es, sp)
    | A.ELet (b, sp) -> A.ELet ({ b with A.bind_expr = go b.A.bind_expr }, sp)
    | A.EIf (c, t, e, sp) -> A.EIf (go c, go t, go e, sp)
    | A.EMatch (sc, brs, sp) ->
      A.EMatch (go sc, List.map (fun (br : A.branch) -> { br with A.branch_body = go br.A.branch_body }) brs, sp)
    | A.ETuple (es, sp) -> A.ETuple (List.map go es, sp)
    | A.ELam (ps, b, sp) -> A.ELam (ps, go b, sp)
    | A.EPipe (a, b, sp) -> A.EPipe (go a, go b, sp)
    | A.EAnnot (x, t, sp) -> A.EAnnot (go x, t, sp)
    | other -> other)

let iter_expr (f : A.expr -> unit) (e : A.expr) : unit =
  ignore (map_expr (fun x -> f x; None) e)

(* The callee [name] resolves to, among the unit's functions (bare or by its
   last qualified component). *)
let find_fn (unit_decls : A.decl list) (name : string) : A.fn_def option =
  List.find_map
    (fun ((_, (fd : A.fn_def)) as pf) ->
      if PI.qualified_of pf = name || ((not (String.contains name '.')) && fd.A.fn_name.A.txt = name) then Some fd
      else None)
    (PI.enum_fns [] unit_decls)

(* A fold-shaped call: the callee returns a bare type variable [b]; one
   argument is a parenthesised lambda whose parameters number the callback's
   domains, exactly one of which is [b] — the accumulator, FIRST for a
   `fold_left` step (`b -> a -> b`), second for a `fold_right` one (`a -> b
   -> b`) — and that parameter is unannotated.  The accumulator's base type
   is read from the argument at the [b]-typed parameter (the initial value):
   an Int or Float literal, a difference of two such literals (`0 - 1`), or
   a parameter of the enclosing function declared Int or Float (refined or
   not).  The checker's annotated-accumulator rule
   (specs/progress/2026-10-18-fold-invariants-phase4.md) has the same shape;
   since 2026-10-25 this also covers the non-literal initial values and the
   second-position accumulator, which v1 skipped. *)
let k7_slots ~(unit_decls : A.decl list) ~(fn : string) (fd : A.fn_def) : slot list =
  let out = ref [] in
  let own = match first_clause fd with Some c -> PI.named_params c | None -> [] in
  let rec unrefine = function A.TyRefine (b, _, _) -> unrefine b | A.TyLinear (_, t) -> unrefine t | t -> t in
  let num name = A.TyCon ({ A.txt = name; A.span = A.dummy_span }, []) in
  let rec init_base (e : A.expr) : A.ty option =
    match e with
    | A.ELit (A.LitInt _, _) -> Some (num "Int")
    | A.ELit (A.LitFloat _, _) -> Some (num "Float")
    | A.EApp (A.EVar { A.txt = "-"; _ }, [ (A.ELit _ as a); (A.ELit _ as b) ], _) -> (
      match init_base a, init_base b with Some x, Some y when x = y -> Some x | _ -> None)
    | A.EVar { A.txt; _ } -> (
      match Option.map unrefine (List.assoc_opt txt own) with
      | Some (A.TyCon ({ A.txt = n; _ }, [])) when n = "Int" || n = "Float" -> Some (num n)
      | _ -> None)
    | _ -> None
  in
  let rec domains = function A.TyArrow (d, r) -> d :: domains r | _ -> [] in
  let visit (e : A.expr) =
    match e with
    | A.EApp (A.EVar { A.txt = callee; _ }, args, _) -> (
      match find_fn unit_decls callee with
      | Some ({ A.fn_ret_ty = Some (A.TyVar b); A.fn_clauses = c :: _; _ }) ->
        let ps = PI.named_params c in
        if List.length ps = List.length args then begin
          let is_b = function A.TyVar v -> v.A.txt = b.A.txt | _ -> false in
          let base =
            List.fold_left2
              (fun acc (_, t) a -> match acc with Some _ -> acc | None -> if is_b t then init_base a else None)
              None ps args
          in
          List.iter2
            (fun (_, t) a ->
              match t, a, base with
              | A.TyArrow _, A.ELam (lps, _, sp), Some base ->
                let ds = domains t in
                if List.length lps = List.length ds && List.length (List.filter is_b ds) = 1 then
                  List.iteri
                    (fun i d ->
                      let (p : A.param) = List.nth lps i in
                      if is_b d && p.A.param_ty = None then
                        out :=
                          { fn; fd;
                            path = Lambda_param { line = sp.A.start_line; col = sp.A.start_col; param = p.A.param_name.A.txt };
                            base;
                            kinds = [ K7 ] }
                          :: !out)
                    ds
              | _ -> ())
            ps args
        end
      | _ -> ())
    | _ -> ()
  in
  if not (excluded fd) then List.iter (fun (c : A.fn_clause) -> iter_expr visit c.A.fc_body) fd.A.fn_clauses;
  List.rev !out

let enumerate ~(is_user : A.span -> bool) (decls : A.decl list) : slot list =
  (* K7 matches a fold's callback parameter as a bare [TyArrow]; the stdlib
     writes it with a capture set (`f : (b, a) -> b needs c`, ocap phase 8c-2),
     which says nothing here, so callees are looked up with sets erased, as
     the checker reads them. *)
  let callees = lazy (Refine_abstract.erase_capture_sets decls) in
  PI.enum_fns [] decls
  |> List.filter (fun (_, (fd : A.fn_def)) -> is_user fd.A.fn_name.A.span)
  |> List.concat_map (fun ((_, fd) as pf) ->
         let fn = PI.qualified_of pf in
         slots_of_fn ~fn fd @ k6_slots ~fn fd @ k7_slots ~unit_decls:(Lazy.force callees) ~fn fd)

(* ── K5 relational element refinements (multi-arg phase 1b, 2026-10-21) ──
   A two-argument container whose slots relate, `Assoc({x : Int | true},
   {y : Int | y > x})`, is proposed only where a caller DEMANDS it (the
   Demand source, nothing else): a call `g(…, f(…), …)` anywhere in the unit
   whose parameter at that position has a relational type passes its type to
   [f]'s return; a call `g(…, x, …)` in [f]'s body does the same for [f]'s
   parameter [x].  The candidate is that parameter type, written whole, when
   its refinement-free spelling is the slot's own type.  The oracle decides. *)

let rec strip (t : A.ty) : A.ty =
  match t with
  | A.TyRefine (b, _, _) -> strip b
  | A.TyCon (n, args) -> A.TyCon (n, List.map strip args)
  | A.TyTuple ts -> A.TyTuple (List.map strip ts)
  | A.TyArrow (a, b) -> A.TyArrow (strip a, strip b)
  | A.TyLinear (l, t) -> A.TyLinear (l, strip t)
  | t -> t

let rec mentions (n : string) (e : A.expr) : bool =
  match e with
  | A.EVar { A.txt; _ } -> txt = n
  | A.EApp (f, xs, _) -> mentions n f || List.exists (mentions n) xs
  | A.ETuple (xs, _) -> List.exists (mentions n) xs
  | A.EField (r, _, _) -> mentions n r
  | _ -> false

(* Some slot's predicate names a sibling slot's binder. *)
let relational (t : A.ty) : bool =
  match t with
  | A.TyCon (_, args) when List.length args >= 2 ->
    let binders = List.filter_map (function A.TyRefine (_, Some n, _) -> Some n.A.txt | _ -> None) args in
    List.exists
      (function
        | A.TyRefine (_, own, pred) ->
          List.exists
            (fun b -> (match own with Some n -> n.A.txt <> b | None -> true) && mentions b pred)
            binders
        | _ -> false)
      args
  | _ -> false

(* A root whose type is a registered container of several arguments, none
   refined: the only kind of root a relation is proposed for. *)
let rel_slots ~(fn : string) (fd : A.fn_def) : slot list =
  let ok (t : A.ty) =
    match t with
    | A.TyCon ({ A.txt = c; _ }, args) ->
      List.length args >= 2 && is_container c && List.for_all (fun a -> strip a = a) args
    | _ -> false
  in
  if excluded fd then []
  else
    match first_clause fd with
    | None -> []
    | Some c ->
      List.filter_map (fun (n, t) -> if ok t then Some { fn; fd; path = Param n; base = t; kinds = [ K5 ] } else None) (PI.named_params c)
      @ (match fd.A.fn_ret_ty with Some t when ok t -> [ { fn; fd; path = Return; base = t; kinds = [ K5 ] } ] | _ -> [])

let same_ty (a : A.ty) (b : A.ty) = render Return (strip a) = render Return (strip b) && render Return a <> None

(* The unit's functions with a relational parameter, by bare and qualified
   name: one pass over the signatures.  Usually empty, and then no body is
   walked at all (walking every body of the unit — the stdlib included —
   with a lookup per call cost ~45 s on one `test/native` file). *)
let relational_params (unit_decls : A.decl list) : (string, (string * A.ty) list) Hashtbl.t =
  let t = Hashtbl.create 8 in
  List.iter
    (fun ((_, (fd : A.fn_def)) as pf) ->
      match first_clause fd with
      | Some c ->
        let ps = PI.named_params c in
        if List.exists (fun (_, ty) -> relational ty) ps then begin
          Hashtbl.replace t (PI.qualified_of pf) ps;
          if not (Hashtbl.mem t fd.A.fn_name.A.txt) then Hashtbl.replace t fd.A.fn_name.A.txt ps
        end
      | None -> ())
    (PI.enum_fns [] unit_decls);
  t

let rel_demands ~(unit_decls : A.decl list) (s : slot) : A.ty list =
  let rel = relational_params unit_decls in
  if Hashtbl.length rel = 0 then []
  else begin
    let out = ref [] in
    let fname = s.fd.A.fn_name.A.txt in
    let last q = match List.rev (String.split_on_char '.' q) with x :: _ -> x | [] -> q in
    let is_target (e : A.expr) =
      match root s.path, e with
      | Return, A.EApp (A.EVar { A.txt; _ }, _, _) -> last txt = fname
      | Param x, A.EVar { A.txt; _ } -> txt = x
      | _ -> false
    in
    let visit (e : A.expr) =
      match e with
      | A.EApp (A.EVar { A.txt = g; _ }, args, _) -> (
        match Hashtbl.find_opt rel g with
        | Some ps when List.length ps = List.length args ->
          List.iter2
            (fun (_, t) a ->
              if is_target a && relational t && same_ty t s.base && not (List.mem t !out) then out := !out @ [ t ])
            ps args
        | _ -> ())
      | _ -> ()
    in
    let bodies =
      match root s.path with
      | Param _ -> List.map (fun (c : A.fn_clause) -> c.A.fc_body) s.fd.A.fn_clauses
      | _ ->
        List.concat_map (fun (_, (fd : A.fn_def)) -> List.map (fun (c : A.fn_clause) -> c.A.fc_body) fd.A.fn_clauses)
          (PI.enum_fns [] unit_decls)
    in
    List.iter (iter_expr visit) bodies;
    !out
  end

(* [s.fd] with the whole root type replaced by [t]. *)
let install_ty (s : slot) (t : A.ty) : A.fn_def =
  let fd = s.fd in
  match root s.path with
  | Return -> { fd with A.fn_ret_ty = Some t }
  | Param x ->
    let upd (p : A.param) = if p.A.param_name.A.txt <> x then p else { p with A.param_ty = Some t } in
    { fd with
      A.fn_clauses =
        List.map
          (fun (c : A.fn_clause) ->
            { c with
              A.fc_params =
                List.map
                  (function A.FPNamed p -> A.FPNamed (upd p) | A.FPDefault (p, e) -> A.FPDefault (upd p, e) | o -> o)
                  c.A.fc_params })
          fd.A.fn_clauses }
  | _ -> fd

(* Functions with a parameter that has no annotation: no base to refine
   (reported `unannotated-signature`, §1.1). *)
let unannotated (decls : A.decl list) : (string * A.span) list =
  PI.enum_fns [] decls
  |> List.filter_map (fun ((_, (fd : A.fn_def)) as pf) ->
         match first_clause fd with
         | Some c
           when List.exists
                  (function
                    | A.FPNamed { A.param_ty = None; _ } | A.FPPat (A.PatVar _) -> true
                    | _ -> false)
                  c.A.fc_params ->
           Some (PI.qualified_of pf, fd.A.fn_name.A.span)
         | _ -> None)

(* ── Installing a hypothesis ─────────────────────────────────────────────── *)

(* Steps from the root to the slot, root-first. *)
let rec steps = function
  | Param _ | Return | Lambda_param _ -> []
  | Elem p -> steps p @ [ `Elem ]
  | Arg (i, p) -> steps p @ [ `Arg i ]
  | Tuple (i, p) -> steps p @ [ `Tuple i ]

let rec refine_at (st : [ `Elem | `Arg of int | `Tuple of int ] list) ~(mk : A.span -> A.expr) ~(sp : A.span) (t : A.ty) : A.ty =
  match st, t with
  | [], _ -> A.TyRefine (t, None, mk sp)
  | _, A.TyLinear (l, t) -> A.TyLinear (l, refine_at st ~mk ~sp t)
  | `Elem :: rest, A.TyCon (n, [ e ]) -> A.TyCon (n, [ refine_at rest ~mk ~sp e ])
  | `Arg i :: rest, A.TyCon (n, args) -> A.TyCon (n, List.mapi (fun j t -> if j = i then refine_at rest ~mk ~sp t else t) args)
  | `Tuple i :: rest, A.TyTuple ts -> A.TyTuple (List.mapi (fun j t -> if j = i then refine_at rest ~mk ~sp t else t) ts)
  | _ -> t

(* [s.fd] with [mk]'s predicate written at the slot, in every clause. *)
let install (s : slot) ~(mk : A.span -> A.expr) : A.fn_def =
  let fd = s.fd in
  let st = steps s.path in
  match root s.path with
  | Return ->
    { fd with A.fn_ret_ty = Option.map (refine_at st ~mk ~sp:fd.A.fn_name.A.span) fd.A.fn_ret_ty }
  | Param x ->
    let upd (p : A.param) =
      if p.A.param_name.A.txt <> x then p
      else { p with A.param_ty = Option.map (refine_at st ~mk ~sp:p.A.param_name.A.span) p.A.param_ty }
    in
    let upd_fp = function
      | A.FPNamed p -> A.FPNamed (upd p)
      | A.FPDefault (p, e) -> A.FPDefault (upd p, e)
      | other -> other
    in
    { fd with
      A.fn_clauses =
        List.map (fun (c : A.fn_clause) -> { c with A.fc_params = List.map upd_fp c.A.fc_params }) fd.A.fn_clauses }
  | Lambda_param { line; col; param } ->
    let mk_ty base = A.TyRefine (base, None, mk A.dummy_span) in
    let rewrite (e : A.expr) =
      match e with
      | A.ELam (ps, b, sp) when sp.A.start_line = line && sp.A.start_col = col ->
        Some
          (A.ELam
             ( List.map
                 (fun (p : A.param) ->
                   if p.A.param_name.A.txt = param then { p with A.param_ty = Some (mk_ty s.base) } else p)
                 ps,
               b, sp ))
      | _ -> None
    in
    { fd with
      A.fn_clauses = List.map (fun (c : A.fn_clause) -> { c with A.fc_body = map_expr rewrite c.A.fc_body }) fd.A.fn_clauses }
  | _ -> fd
