(** Settling early uses: comparing each use of a function that came before the
    function's type was known with its definition, and generalizing a
    recursive group of functions together.

    [Typecheck_env] holds the records ([early_fn], [early_use]) and gives a use
    its type ([use_early]).  This module is what happens once a function has
    been checked ([early_define]): if its type rests on uses not settled yet
    it stays [Open], else it is [Closed] and every use of it is compared with
    its scheme ([settle_use]).  [settle] closes the open functions whose uses
    all lead to checked functions, one strongly connected group at a time,
    callees first.  That is Hindley-Milner's treatment of a binding group,
    reached without moving a declaration: a use in an actor, a module-level
    `let`, another module or a function above a `let` waits in the same way
    as one member of a recursive group.

    Why it is sound.  A use's type mentions what is not known only through
    variables at [open_level] (or level 0), which nothing generalizes over, so
    a scheme is final only when no such variable is left in it.  A use of a
    fully annotated function takes the annotation's scheme, as polymorphic
    recursion needs; it is still compared with the definition's own scheme,
    which can carry constraints the annotation does not say.

    [include], not [open], at the call site, as for the other parts of
    [Typecheck]. *)

open Typecheck_journal
include Typecheck_unify

(** Is [t] a type an unsettled early use may still find?
    What is asked of it is not decided at this declaration's end. *)
let awaits_early_use t =
  !early.et_unsettled > 0
  && (match repr t with
      | TVar { contents = Unbound (_, l) } -> l <= open_level
      | _ -> false)

(** Does a part of [t] still wait for an early use to be settled? *)
let mentions_early_use t =
  !early.et_unsettled > 0
  && (let rec go t = match repr t with
      | TVar { contents = Unbound (_, l) } -> l <= open_level
      | TVar _ | TChan _ | TNat _ | TError -> false
      | TCon (_, ts) | TTuple ts -> List.exists go ts
      | TArrow (a, b) | TNatOp (_, a, b) -> go a || go b
      | TRecord flds -> List.exists (fun (_, t) -> go t) flds
      | TLin (_, t) | TRefine (t, _, _) -> go t in
      go t)

(** Run [k], a judgement about a value of type [t], once [t] no longer waits
    for an early use (or at the end of the check). *)
let after_early_use t k = !early.et_later <- (t, k) :: !early.et_later

let run_later ~all =
  let ready, rest =
    List.partition (fun (t, _) -> all || not (mentions_early_use t)) !early.et_later in
  !early.et_later <- rest;
  List.iter (fun (_, k) -> k ()) (List.rev ready)

(* The span a mismatch is reported at when the use has none of its own (a
   signature check, `let*`): the definition. *)
let use_span_of u = Option.value ~default:u.eu_target.ef_span u.eu_span

(* Compare one part of a use ([used]) with the definition's ([defined], fresh
   from its scheme).  The first pass links the definition's fresh variables to
   the use's, never the other way round, so a type variable of a function
   already generalized keeps its identity (lowering matches a function's
   recorded types with its scheme by variable id).  It reports nothing: a
   mismatch is reported by the second pass, with the use as what was provided. *)
let compare_part env ~span ~report used defined =
  let quiet = { env with errors = Err.create () } in
  unify quiet ~span ~reason:None defined used;
  if Err.has_errors quiet.errors then begin
    let before = env.errors.Err.diagnostics in
    report ();
    if env.errors.Err.diagnostics == before then
      List.iter (Err.report env.errors) (List.rev quiet.errors.Err.diagnostics)
  end

(** Compare the use [u] with [sch], its target's scheme, and raise the
    scheme's constraints on it. *)
let settle_use (u : early_use) sch =
  u.eu_done <- true;
  !early.et_unsettled <- !early.et_unsettled - 1;
  let env = u.eu_env and f = u.eu_target in
  let level = match u.eu_owner with
    | Some { ef_state = Closed _; _ } | None -> 0
    | Some _ -> open_level in
  let defined =
    instantiate_known ?use_span:u.eu_span ~use_name:u.eu_name ~skip:u.eu_skip level env sch in
  let nparams = match f.ef_def with
    | Some { Ast.fn_clauses = c :: _; _ } -> List.length c.Ast.fc_params
    | _ -> 0 in
  let label what =
    if f.ef_span.Ast.file = (use_span_of u).Ast.file && f.ef_span <> use_span_of u then
      [ { Err.lbl_span = f.ef_span; lbl_message = what } ]
    else [] in
  (* The definition's label goes on whatever [unify] reports. *)
  let report_with what f () =
    let before = env.errors.Err.diagnostics in
    f ();
    let rec relabel ds =
      if ds == before then ds
      else match ds with
        | [] -> []
        | d :: rest -> { d with Err.labels = d.Err.labels @ label what } :: relabel rest in
    env.errors.Err.diagnostics <- relabel env.errors.Err.diagnostics in
  let rec go i args used defined =
    match repr used, repr defined with
    | TArrow (ua, ur), TArrow (da, dr) when i < nparams ->
      let span, args = match args with
        | s :: rest -> (s, rest) | [] -> (use_span_of u, []) in
      compare_part env ~span ua da
        ~report:(report_with (Printf.sprintf "`%s` takes `%s` here" f.ef_name (pp_ty (repr da)))
                   (fun () ->
                      unify env ~span ua da
                        ~reason:(Some (RBuiltin
                          (Printf.sprintf "This is argument #%d of `%s`, by its definition."
                             (i + 1) f.ef_name)))));
      go (i + 1) args ur dr
    | _ ->
      let span = use_span_of u in
      let whole = i = 0 || nparams = 0 in
      let what = Printf.sprintf "`%s` %s `%s`" f.ef_name
          (if whole then "is" else "returns") (pp_ty (repr defined)) in
      (* What the definition gives is what was provided; the use expects. *)
      compare_part env ~span used defined
        ~report:(report_with what
                   (fun () ->
                      unify env ~span defined used
                        ~reason:(Some (RBuiltin
                          (Printf.sprintf "This use expects another %s than the definition of `%s` gives."
                             (if whole then "type" else "result") f.ef_name)))))
  in
  go 0 u.eu_args u.eu_ty defined;
  settle_fields env ~span:(use_span_of u)

let close_early f sch =
  f.ef_state <- Closed sch;
  !early.et_open <- List.filter (fun g -> g != f) !early.et_open;
  (match f.ef_on_close with Some k -> f.ef_on_close <- None; k () | None -> ());
  List.iter (fun u -> if not u.eu_done then settle_use u sch) (List.rev f.ef_uses);
  f.ef_uses <- []

(* [sch] with the variables it left open quantified too. *)
let quantify_open sch =
  match scheme_open_vars sch with
  | [] -> sch
  | extra ->
    let subst = List.map (fun id -> (id, TVar (ref (Unbound (id, 0))))) extra in
    (match sch with
     | Mono t -> Poly (extra, [], subst_vars subst t)
     | Poly (ids, cs, t) -> Poly (ids @ extra, cs, subst_vars subst t))

let scheme_constraints = function Mono _ -> [] | Poly (_, cs, _) -> cs

(* Does [f]'s signature give every parameter and the result a type? *)
let fully_annotated f = match f.ef_def with
  | Some { Ast.fn_clauses = [ c ]; fn_ret_ty = Some _; _ } ->
    List.for_all (function
        | Ast.FPNamed p | Ast.FPDefault (p, _) -> p.Ast.param_ty <> None
        | Ast.FPPat _ -> false) c.Ast.fc_params
  | _ -> false

let unsettled_deps f = List.filter (fun u -> not u.eu_done) f.ef_deps

(* Close one group of open functions whose unsettled uses all lead to each
   other. *)
let close_group env (group : early_fn list) =
  let partial f = match f.ef_state with Open s -> s | _ -> assert false in
  let uses = List.concat_map (fun f -> List.rev (unsettled_deps f)) group in
  let settle scheme_of = List.iter (fun u ->
      let sch = scheme_of u.eu_target in
      settle_use u sch;
      u.eu_skip <- List.length (scheme_constraints sch)) in
  (* An unannotated member has one type inside the group.  A fully annotated
     one is as generic there as its signature says (polymorphic recursion), so
     its uses are compared last, with its type generalized; compared earlier
     they would tie its type variables to one use's types.  Every variable in
     its type is written in the signature, and one that turns out not to be
     generic is an error of its own ([ef_on_close]), so generalizing before
     the last uses are settled cannot accept a wrong one. *)
  let annotated, plain = List.partition (fun u -> fully_annotated u.eu_target) uses in
  settle partial plain;
  settle (fun f -> quantify_open (partial f)) annotated;
  settle_fields env ~span:(List.hd group).ef_span;
  let finals = List.map (fun f ->
      (f, ref (lift_pending_constraints env 0 (quantify_open (partial f))))) group in
  (* A constraint one member raises on its own type variable holds for the
     members that pass theirs to it; go round until none is new. *)
  let count () =
    List.fold_left (fun n (_, s) -> n + List.length (scheme_constraints !s)) 0 finals in
  let rec spread n =
    List.iter (fun u ->
        let sch = !(List.assq u.eu_target finals) in
        let n = List.length (scheme_constraints sch) in
        if n > u.eu_skip then begin
          let quiet = { u.eu_env with errors = Err.create () } in
          let t = instantiate_known ?use_span:u.eu_span ~use_name:u.eu_name
              ~skip:u.eu_skip open_level u.eu_env sch in
          unify quiet ~span:(use_span_of u) ~reason:None t u.eu_ty;
          u.eu_skip <- n
        end) uses;
    List.iter (fun (_, s) -> s := lift_pending_constraints env 0 !s) finals;
    let n' = count () in
    if n' > n then spread n' in
  if count () > 0 then spread (count ());
  List.iter (fun (f, s) -> close_early f !s) finals

(** Close every open function that waits for nothing unchecked: strongly
    connected groups of the graph "[f] has an unsettled early use of [g]",
    callees first. *)
let settle_early env =
  match !early.et_open with
  | [] -> ()
  | opens ->
    let index : (int, int) Hashtbl.t = Hashtbl.create 16 in
    let low = Hashtbl.create 16 and blocked = Hashtbl.create 16 in
    let id f = match f.ef_ph with TVar { contents = Unbound (i, _) } -> i | _ -> -1 in
    let stack = ref [] and next = ref 0 and groups = ref [] in
    let rec visit f =
      let v = id f in
      Hashtbl.replace index v !next; Hashtbl.replace low v !next; incr next;
      stack := f :: !stack;
      List.iter (fun u ->
          let g = u.eu_target in
          let w = id g in
          match g.ef_state with
          | Unchecked | Checking _ -> Hashtbl.replace blocked v ()
          | Closed _ -> ()
          | Open _ ->
            if not (Hashtbl.mem index w) then begin
              visit g;
              Hashtbl.replace low v (min (Hashtbl.find low v) (Hashtbl.find low w))
            end else if List.memq g !stack then
              Hashtbl.replace low v (min (Hashtbl.find low v) (Hashtbl.find index w));
            if Hashtbl.mem blocked w then Hashtbl.replace blocked v ())
        (unsettled_deps f);
      if Hashtbl.find low v = Hashtbl.find index v then begin
        let rec pop acc = match !stack with
          | g :: rest -> stack := rest; if g == f then g :: acc else pop (g :: acc)
          | [] -> acc in
        let group = pop [] in
        if List.exists (fun g -> Hashtbl.mem blocked (id g)) group then
          List.iter (fun g -> Hashtbl.replace blocked (id g) ()) group
        else groups := group :: !groups
      end in
    List.iter (fun f -> if not (Hashtbl.mem index (id f)) then visit f) (List.rev opens);
    List.iter (close_group env) (List.rev !groups)

(** [f] has been checked and [partial] is its type, generalized over what its
    own body leaves free but not over what its early uses leave unknown. *)
let early_define env f partial =
  let ids = match partial with Mono _ -> [] | Poly (ids, _, _) -> ids in
  (* Even with nothing unknown in its type, [f] waits for a use whose type
     mentions [f]'s own type variables: the target may turn out to need
     something of them ([Declared]). *)
  let waits u =
    ids <> [] && List.exists (fun id -> List.mem id ids) (open_vars [ u.eu_ty ]) in
  let used_early = f.ef_uses <> [] in
  let stays_open =
    scheme_open_vars partial <> [] || List.exists waits (unsettled_deps f) in
  if stays_open then begin
    f.ef_state <- Open partial;
    !early.et_open <- f :: !early.et_open
  end else close_early f partial;
  (* Nothing that waits is nearer its answer unless it waited for [f]. *)
  if used_early || stays_open then begin
    settle_early env;
    if !early.et_later <> [] then run_later ~all:false
  end

(** The end of a check: what is still open rests on a function that never got
    a type.  Every name bound to an [early_fn] is rebound to its scheme. *)
let finish_early env =
  List.iter (fun f -> match f.ef_state with
      | Open s -> f.ef_state <- Closed (quantify_open s)
      | _ -> ()) !early.et_open;
  !early.et_open <- [];
  !early.et_unsettled <- 0;
  run_later ~all:true;
  if Hashtbl.length !early.et_by_id = 0 then env
  else
    { env with vars =
        StrMap.fold (fun k sch vars ->
            let sch' = early_resolve sch in
            if sch' == sch then vars else StrMap.add k sch' vars) env.vars env.vars }
