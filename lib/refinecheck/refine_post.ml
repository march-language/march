(** Refinement checking, §16–§18: postconditions.

    Moved VERBATIM out of [Refine_check] (R5 of
    [specs/plans/2026-08-28-refine-check-decomposition.md]):

      §16 Postcondition checking
      §17 Postconditions by induction
      §18 Function-level postcondition entry points and gating

    The mirror of [Refine_call]'s §15: where [check_call] proves a callee's
    PREconditions at a call site, [check_post] proves a function's return
    refinement holds on every tail, and §17 discharges the recursive cases by
    structural induction.

    [check_post] is invoked twice per refined-return function — once from the
    [gate_unverified_posts] pre-pass with [~emit:false], once from the walk
    with [emit = true] — and both are threaded as [~record:emit], so only the
    reporting run records an outcome and no postcondition is counted twice.
    Preserve that pairing when touching anything here; the obligation COUNTS
    are what [scripts/refine-oracle.sh] pins.

    Verify against the REJECT corpus. Forcing [check_post] to return [true]
    (every postcondition "holds") leaves all 298 of refine-oracle's accepting
    fixtures byte-identical and is caught only by
    `dune build @types-check --force`. Measured. *)

include Refine_call

(* =================================================================
   §16 Postcondition checking
   ================================================================= *)

(* ── Postconditions: a function's return value must satisfy its return
   refinement.  We check each *tail* expression (a return position) under the
   path/scope reaching it, with the same definite-failure soundness stance. ── *)

(* The return refinements [check_post] can discharge DIRECTLY: an Int return, or
   a record return (whose SMT sort name is reported so [check_post] can reflect
   `_.field`).  A variant-ADT return is deliberately absent — it is proven, when
   it can be, by [check_post_induction] instead. *)
let return_refine_ext (fd : A.fn_def) : (string * A.expr * string option) option =
  match fd.A.fn_ret_ty with
  | Some (A.TyRefine (base, binder, pred)) when is_int_base base ->
    Some (binder_name binder, pred, None)
  | Some (A.TyRefine (base, binder, pred)) when is_bool_base base ->
    Some (binder_name binder, pred, Some bool_sort)
  | Some (A.TyRefine (base, binder, pred)) when is_float_base base ->
    Some (binder_name binder, pred, Some float_sort)
  (* A String return, at the opaque `Str` sort a String PARAMETER already
     reflects to ([refined_param_ty]).  Absent until 2026-09-13: a
     `{String | ...}` return fell through to [check_post_induction], which
     has nothing to say about a non-ADT, and filed NOTHING — not even a
     skip — so `--refine-report` could not tell "no return refinement" from
     "silently unchecked" (specs/todos/2026-09-03-string-return-…). *)
  | Some (A.TyRefine (base, binder, pred)) when is_string_base base ->
    Some (binder_name binder, pred, Some str_sort)
  | Some (A.TyRefine (A.TyCon ({ A.txt = name; _ }, []) as base, binder, pred))
    when is_record_base base ->
    Some (binder_name binder, pred, Some (adt_sort_name ~arity:0 name))
  (* A LIST return, at the MEASURE-ONLY marker: the returned list is never a
     datatype term (its heads are opaque `Elem`), but its MEASURES are —
     `elts(_)` over a literal or a returned parameter (set refinements,
     specs/2026-09-13-set-refinements-design.md).  Before this arm a
     `{List(Int) | …}` return fell through to [check_post_induction] and,
     lacking an axiomatised list measure, filed nothing at all. *)
  | Some (A.TyRefine ((A.TyCon ({ A.txt = "List"; _ }, _) as base), binder, pred))
    when is_adt_base base ->
    Some (binder_name binder, pred, Some (meas_sort_name "List"))
  (* A TUPLE return, at its datatype `$Tup<n>` ([tuple_adt]).  Not the
     engine's record path, which would read `$Tup<n>` as a record sort:
     [check_fn_post_verdict_core] sends it to the walk
     ([post_walk_verdict]), which checks each tail as a value of the
     tuple's instance sort, as a tuple-typed parameter is checked. *)
  | Some (A.TyRefine (A.TyTuple ts, binder, pred)) when List.length ts >= 2 ->
    Some (binder_name binder, pred, Some (tuple_adt (List.length ts)))
  | _ -> None

(* Return-position expressions of a body, each with the path reaching it and
   the names bound on the way down (by an inner `match` arm's pattern or a
   `let` in a block ahead of the tail), innermost first.  [check_post_induction]
   needs the binders: a tail reached under an inner pattern that REBINDS a name
   its VC already gives a meaning to (`Cons(h2, t)` inside the arm that bound
   `t` from the scrutinee) must not be checked as if its `t` were the outer
   one — see [check_tails] there. *)
let rec tails_bound ?(checked_fact = fun (_ : A.expr) -> false)
    (path : (A.expr * bool) list) (bound : string list) (e : A.expr) :
    ((A.expr * bool) list * A.expr * string list) list =
  let tails_bound = tails_bound ~checked_fact in
  match e with
  | A.EBlock (es, _) ->
    (match List.rev es with
     | last :: _ ->
       (* A `let` before the tail REBINDS its names, so any fact the path
          context holds about them is about the outer value — retire it
          (see [path_shadow]). *)
       let path, bound =
         List.fold_left
           (fun (p, bd) e ->
             match e with
             | A.ELet (b, _) ->
               let ns = pat_binders b.A.bind_pat in
               (path_shadow p ns, ns @ bd)
             | A.ELetFn (n, _, _, _, _) -> (p, n.A.txt :: bd)
             | A.EAssert (claim, _) when checked_fact e -> ((claim, false) :: p, bd)
             | _ -> (p, bd))
           (path, bound) es
       in
       tails_bound path bound last
     | [] -> [ (path, e, bound) ])
  | A.EIf (c, t, el, _) ->
    tails_bound ((c, false) :: path) bound t @ tails_bound ((c, true) :: path) bound el
  | A.ERestrict (_, b, _) -> tails_bound path bound b
  | A.EMock (_, _, b, _) -> tails_bound path bound b
  (* A later `cond` arm, and any `match` arm but an irrefutable first one,
     is reached under conditions this path does not record (the earlier
     conditions' failure, the pattern itself): the opaque marker, which is
     `true` to the solver and tells [check_call] not to take a model as a
     definite counterexample (review of 8e5c15c48). *)
  | A.ECond (arms, _) ->
    List.concat
      (List.mapi
         (fun i (c, b) ->
           let path = if i = 0 then path else opaque_path_marker :: path in
           tails_bound ((c, false) :: path) bound b)
         arms)
  | A.EMatch (scrut, branches, _) ->
    List.concat
      (List.mapi
         (fun i (br : A.branch) ->
           let ns = pat_binders br.A.branch_pat in
           let path = path_shadow path ns in
           let path =
             if i = 0 && irrefutable_pat br.A.branch_pat then path else opaque_path_marker :: path
           in
           let path =
             match list_pattern_fact scrut br.A.branch_pat with
             | Some f -> (f, false) :: path
             | None -> path
           in
           let path =
             match list_pattern_len_fact scrut br.A.branch_pat with
             | Some f -> (f, false) :: path
             | None -> path
           in
           let p = match br.A.branch_guard with Some g -> (g, false) :: path | None -> path in
           tails_bound p (ns @ bound) br.A.branch_body)
         branches)
  (* A `let?` / `let*` stays ONE tail: its early `Err` exit (or the
     `flat_map` callback a `let*` becomes) is not a syntactic tail, so its
     continuation must not be walked as if it were the only return.  Its
     pattern's binders are recorded all the same, so a rule consulting
     [bound] (a rebinding of a name the contract mentions) treats the tail as
     under them rather than relying on the whole expression being
     unreflectable. *)
  | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) -> [ (path, e, pat_binders p @ bound) ]
  | _ -> [ (path, e, bound) ]

(* ── `let r = f(args)` ahead of a return tail (C1's let form, 2026-10-26) ──
   Per tail, in [tails_bound]'s order, the block `let`s of a plain name to a
   direct call that are still in force at the tail, innermost first.  A
   binding is RETIRED when its name, or any name its call mentions, is bound
   again before the tail (a later `let`, a local `fn`, a `match` arm's
   pattern, a `let?`/`let*` pattern), so the call's arguments denote at the
   tail exactly what they denoted at the `let`.  A call that mentions its own
   name (`let x = inc(x)`) is never recorded: its argument is the OUTER
   binding.  [check_post] reads the name as a fresh value carrying the
   callee's PROVED return ([post_lookup]); nothing here assumes anything. *)
let rec tails_let_calls (lets : (string * A.expr) list) (e : A.expr) : (string * A.expr) list list =
  let retire ns lets =
    if ns = [] then lets
    else List.filter (fun (n, rhs) -> not (List.mem n ns) && not (Refine_scope.expr_mentions ns rhs)) lets
  in
  match e with
  | A.EBlock (es, _) ->
    (match List.rev es with
     | last :: _ ->
       let lets =
         List.fold_left
           (fun lets e ->
             match e with
             | A.ELet (b, _) ->
               let lets = retire (pat_binders b.A.bind_pat) lets in
               (match b.A.bind_pat, b.A.bind_expr with
                | A.PatVar n, (A.EApp (A.EVar { A.txt = f; _ }, _, _) as rhs)
                  when (not (List.mem f predicate_operators))
                       && not (Refine_scope.expr_mentions [ n.A.txt ] rhs) ->
                  (n.A.txt, rhs) :: lets
                | _ -> lets)
             | A.ELetFn (n, _, _, _, _) -> retire [ n.A.txt ] lets
             | _ -> lets)
           lets es
       in
       tails_let_calls lets last
     | [] -> [ lets ])
  | A.EIf (_, t, el, _) -> tails_let_calls lets t @ tails_let_calls lets el
  | A.ERestrict (_, b, _) -> tails_let_calls lets b
  | A.EMock (_, _, b, _) -> tails_let_calls lets b
  | A.ECond (arms, _) -> List.concat_map (fun (_, b) -> tails_let_calls lets b) arms
  | A.EMatch (_, branches, _) ->
    List.concat_map
      (fun (br : A.branch) -> tails_let_calls (retire (pat_binders br.A.branch_pat) lets) br.A.branch_body)
      branches
  | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) -> [ retire (pat_binders p) lets ]
  | _ -> [ lets ]

(* ── A tail's inner binders, apart from the names its checker already knows ─
   A tail is checked in an env built ABOVE it (a clause's parameters, a
   lambda's), but its path conditions were collected on the way DOWN, under
   whatever an inner `match` arm or `let` bound.  [tails_bound]'s
   [path_shadow] drops the facts collected before such a binder, so every
   mention of a [bound] name still in the path (or in the tail) is about the
   INNER binding — but read in the outer env it lands on the same SMT name as
   the parameter it shadows.  `fn g2(n : {Int | _ < 0}, p) : {Int | _ > 0}`
   with `Some(n) -> if n > 5 do 0 - 7 else 1 end` put `n < 0` and `n > 5` on
   one `n`, and the contradiction proved the false `-7` tail.  Renaming the
   inner binding to a fresh name ([inner_name]) in both the path and the tail
   keeps every fact about it (no precision lost) and never conflates.

   Only names that clash are renamed, so a local `fn` the tail calls keeps
   the name [post_lookup] resolves it by. *)
let inner_name (n : string) : string = n ^ "$in"

(* [rename_free_checked env e]: [e] with every FREE occurrence of a name in
   [env] renamed, capture-avoiding: a lambda's parameters, a `match` arm's or
   `let`'s pattern, a local `fn`'s name and parameters and a `let?`/`let*`
   pattern stop the renaming of the names they rebind, for the scope they
   bind.  Application heads are renamed too (a let-bound lambda reusing a
   callback parameter's name is the inner value, not the parameter).  The
   flag is false when a form this does not know still mentions a renamed name:
   that occurrence was NOT renamed and must not be read ([rename_path] drops
   such a fact; a tail with one gets no scalar demand hook). *)
let rename_free_checked ?(proof_scope = false) (env : (string * string) list) (e : A.expr) : A.expr * bool =
  let complete = ref true in
  let drop env ns = List.filter (fun (n, _) -> not (List.mem n ns)) env in
  let pnames (ps : A.param list) = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
  let rec go env e =
    if env = [] then e
    else
      match e with
      | A.EVar n -> (match List.assoc_opt n.A.txt env with Some m -> A.EVar { n with A.txt = m } | None -> e)
      | A.ELit _ | A.EHole _ | A.EResultRef _ -> e
      | A.EApp (f, args, sp) -> A.EApp (go env f, List.map (go env) args, sp)
      | A.ETuple (es, sp) -> A.ETuple (List.map (go env) es, sp)
      | A.ECon (c, es, sp) -> A.ECon (c, List.map (go env) es, sp)
      | A.EAtom (a, es, sp) -> A.EAtom (a, List.map (go env) es, sp)
      | A.EField (r, n, sp) -> A.EField (go env r, n, sp)
      | A.EAnnot (x, t, sp) -> A.EAnnot (go env x, ty env t, sp)
      | A.EIf (c, t, el, sp) -> A.EIf (go env c, go env t, go env el, sp)
      | A.EAssert (p, sp) when proof_scope -> A.EAssert (go env p, sp)
      | A.EProof (A.PAssertBy (p, hints), sp) when proof_scope ->
        let inner = match March_ast.Bounded_pred.forall_view p with
          | Some q -> drop env [q.binder.txt]
          | None -> env
        in
        A.EProof (A.PAssertBy (go env p, List.map (go inner) hints), sp)
      | A.EProof (p, sp) when proof_scope -> A.EProof (A.map_proof (go env) p, sp)
      | A.ERestrict (es, b, sp) -> A.ERestrict (List.map (go env) es, go env b, sp)
      | A.EMock (es, h, b, sp) -> A.EMock (List.map (go env) es, go env h, go env b, sp)
      | A.ECond (arms, sp) -> A.ECond (List.map (fun (c, b) -> (go env c, go env b)) arms, sp)
      | A.ERecord (fs, sp) -> A.ERecord (List.map (fun (n, v) -> (n, go env v)) fs, sp)
      | A.ERecordUpdate (r, fs, sp) ->
        A.ERecordUpdate (go env r, List.map (fun (n, v) -> (n, go env v)) fs, sp)
      | A.ELam (ps, body, sp) ->
        let local, ps = params env ps in
        A.ELam (ps, go local body, sp)
      | A.EMatch (x, brs, sp) ->
        A.EMatch
          ( go env x
          , List.map
              (fun (br : A.branch) ->
                let env' = drop env (pat_binders br.A.branch_pat) in
                { br with
                  A.branch_guard = Option.map (go env') br.A.branch_guard
                ; A.branch_body = go env' br.A.branch_body })
              brs
          , sp )
      | A.EBlock (es, sp) ->
        let _, es' =
          List.fold_left
            (fun (env, acc) e ->
              match e with
              | A.ELet (b, lsp) ->
                (drop env (pat_binders b.A.bind_pat), A.ELet (binding env b, lsp) :: acc)
              | A.ELetFn (n, ps, rt, body, lsp) ->
                (* The name is in scope in its own body (recursion). *)
                let env = drop env [ n.A.txt ] in
                let local, ps = params env ps in
                (env, A.ELetFn (n, ps, Option.map (ty local) rt, go local body, lsp) :: acc)
              | e -> (env, go env e :: acc))
            (env, []) es
        in
        A.EBlock (List.rev es', sp)
      | A.ELet (b, sp) -> A.ELet (binding env b, sp)
      | A.ELetQ (p, e1, e2, sp) -> A.ELetQ (p, go env e1, go (drop env (pat_binders p)) e2, sp)
      | A.ELetStar (p, e1, e2, sp) -> A.ELetStar (p, go env e1, go (drop env (pat_binders p)) e2, sp)
      | _ ->
        if expr_mentions (List.map fst env) e then complete := false;
        e
  and binding env (b : A.binding) =
    { b with A.bind_ty = Option.map (ty env) b.A.bind_ty; bind_expr = go env b.A.bind_expr }
  and params env ps =
    List.fold_left_map (fun env (p : A.param) ->
      let p = { p with A.param_ty = Option.map (ty env) p.A.param_ty } in
      drop env (pnames [p]), p) env ps
  and ty env t =
    if not proof_scope || env = [] then t
    else match t with
    | A.TyRefine (base, binder, p) ->
      let inner = match binder with Some n -> drop env [n.A.txt] | None -> env in
      A.TyRefine (ty env base, binder, go inner p)
    | A.TyArrow (a, b) ->
      let inner = match a with A.TyRefine (_, Some n, _) -> drop env [n.A.txt] | _ -> env in
      A.TyArrow (ty env a, ty inner b)
    | A.TyCon (n, args) -> A.TyCon (n, List.map (ty env) args)
    | A.TyTuple ts -> A.TyTuple (List.map (ty env) ts)
    | A.TyRecord fs -> A.TyRecord (List.map (fun (n, t) -> n, ty env t) fs)
    | A.TyLinear (l, t) -> A.TyLinear (l, ty env t)
    | A.TyScoped t -> A.TyScoped (ty env t)
    | A.TyNeeds (t, needs) -> A.TyNeeds (ty env t, needs)
    | A.TyNatOp (op, a, b) -> A.TyNatOp (op, ty env a, ty env b)
    | A.TyVar _ | A.TyNat _ | A.TyChan _ -> t
  in
  let e' = go env e in
  (e', !complete)

let rename_free (env : (string * string) list) (e : A.expr) : A.expr = fst (rename_free_checked env e)

(* [names] (the [bound] names that clash with the checker's env) renamed apart
   in a tail's path conditions.  A fact the renaming could not complete is
   dropped: weaker, never conflated. *)
let rename_path (names : string list) (path : (A.expr * bool) list) : (A.expr * bool) list =
  let env = List.map (fun n -> (n, inner_name n)) (List.sort_uniq compare names) in
  if env = [] then path
  else
    List.filter_map
      (fun (c, neg) ->
        match rename_free_checked env c with
        | c', true -> Some (c', neg)
        | _, false -> None)
      path

(* Return-position expressions of a body, each with the path reaching it. *)
let tails (path : (A.expr * bool) list) (e : A.expr) : ((A.expr * bool) list * A.expr) list =
  List.map (fun (p, t, _) -> (p, t)) (tails_bound path [] e)

(* Facts true throughout the body: each refined param contributes its predicate. *)
(* Returns (decls, assumptions, has_record).
   Int entries: declare an SInt const, reflect predicate over it.
   Record entries: declare a datatype const (SData sort_name), reflect the
   predicate with a field resolver so `s.field` becomes the SMT selector
   applied to the opaque const.  `has_record` is true when any record entry
   is present — signals check_post to include the datatype preamble. *)
(* The fifth component, [complete], is true when EVERY refined scope entry's
   own predicate was loaded as an assumption.  [check_post] may treat a
   satisfiable model as a definite violation (the record fast path) only when
   it is: a model is a real input only if it satisfies every precondition the
   function declares, and a promise that failed to load is a precondition the
   solver never saw.  The shape that exposed this: a record parameter (which
   turns the fast path on) next to `xs : {List(Int) | len(_) > 0 &&
   member(1, elts(_))}`, whose promise does not translate because of `len`,
   so `elts(xs) = {}` — an input the contract forbids — was reported as the
   counterexample to a return of `xs`. *)
let scope_facts ?(env : (string * Smt.sort) list = []) (sc : scope)
    : (string * Smt.sort) list * Smt.term list * bool * bool * bool =
  let has_string =
    List.exists (fun (_, (_, _, sort)) -> sort = Some str_sort) sc
  in
  let dropped = ref false in
  (* A name an entry's predicate mentions that is no entry of its own (an
     unrefined sibling parameter, `k : {Int | _ > x}` beside `x : Int`)
     still needs a declaration, at its declared scalar sort ([env], the
     clause's parameter sorts) or the Int default: left undeclared, z3
     rejected the query (`unknown constant x`) and the obligation was a
     silent skip.  A name a later producer declares at another sort is a
     two-sort declaration, which [check_post] turns into a recorded
     `sort-conflict` skip (demand chains, 2026-10-24). *)
  let free_decls = ref [] in
  let free_const n =
    if (not (List.mem_assoc n sc)) && not (List.mem_assoc n !free_decls) then
      free_decls := (n, Option.value (List.assoc_opt n env) ~default:Smt.SInt) :: !free_decls;
    Some (Smt.Const n)
  in
  let loaded ds asm has_rec = function
    | Some qa -> (ds, qa :: asm, has_rec)
    | None -> dropped := true; (ds, asm, has_rec)
  in
  let ds, asm, has_rec =
  List.fold_left
    (fun (ds, asm, has_rec) (name, (b, q, sort)) ->
      match sort with
      (* Every SCALAR entry — the original Int (`None`) and now Bool — declares
         one constant at its own sort and loads its predicate over it.  The sort
         must come from the marker, not be assumed `Int`: a Bool constant used
         where the VC says `Int` is exactly the one-symbol-two-sorts rejection
         the string and record paths already guard against. *)
      | _ when scalar_sort_of_marker sort <> None ->
        let s = scalar_sort_or_int sort in
        let c = Smt.Const name in
        let rv n = if n = b || n = "_" then Some c else free_const n in
        let ds = (name, s) :: ds in
        loaded ds asm has_rec (smt_of ~resolve_var:rv ~resolve_measure:(fun _ _ -> None) q)
      | None -> (ds, asm, has_rec)
      (* A String-refined entry declares a `Str` constant and loads its
         predicate, but MUST NOT set [has_rec]: that flag switches check_post
         onto the "a SAT model is a definite violation" path, which is only
         justified when the scope pins a concrete record.  An opaque `Str` pins
         nothing, so flipping it there would be a false-positive engine. *)
      | Some sort_name when sort_name = str_sort ->
        let c = Smt.Const name in
        let ds = (name, Smt.sdata str_sort) :: ds in
        let rv n = if n = b || n = "_" then Some c else None in
        let rm m n =
          if m = "len" && string_len_available () && (n = b || n = "_") then
            Some (Smt.App (strlen_fn, [ c ]))
          else None
        in
        loaded ds asm has_rec (smt_of ~resolve_var:rv ~resolve_measure:rm q)
      (* A MEASURE-ONLY entry ([meas_sort_prefix]) contributes NOTHING here, and
         must not fall into the ADT arm below: `$Meas:M_List` is a marker, not a
         declared sort, so `(declare-const xs $Meas:M_List)` would be a z3
         `(error …)` on the shared solver channel — and setting [has_rec] off a
         list predicate would switch [check_post] onto its "a SAT model is a
         definite violation" branch with nothing concrete pinned, which is a
         false-positive engine.  Skipping leaves [check_post] behaving exactly as
         it did before these entries existed; carrying a list measure through a
         POSTcondition is a separate piece of work. *)
      | Some sort_name when is_meas_sort sort_name ->
        (* …except for its SET facts: `elts(_)` in the entry's own predicate is
           the constant `elts$name`, the very symbol [check_post]'s resolvers
           build for `elts(name)` in the return predicate.  Anything else in
           the predicate (a bare binder, `len`) drops the whole fact, as
           before — carrying `len` through a postcondition is still separate
           work, and adding only what set contracts need keeps every existing
           verdict where it was. *)
        (* …and, since 2026-12-13, for its LENGTH facts: `len(_)` is the Int
           constant `len$name`, the symbol [check_post]'s [resolve_measure]
           builds for `len(name)` in a path fact (`Nil ->` gives `len(xs) ==
           0`) or in the return predicate.  A length predicate may name
           sibling parameters (`len(_) == n`), declared as a scalar entry's
           free names are.  A predicate mixing a set measure with a free name
           (`member(k, elts(_))`) still drops whole: the name's sort would be
           a guess against the set's element sort. *)
        let free_used = ref false in
        let rv n = if n = b || n = "_" || n = name then None else (free_used := true; free_const n) in
        let used = ref [] in
        let len_used = ref false in
        let rm m n =
          if n = b || n = "_" || n = name then
            if is_builtin_set_measure m then begin
              let c = set_const m name in
              if not (List.mem c !used) then used := c :: !used;
              Some (Smt.Const c)
            end
            else if m = "len" then begin
              len_used := true;
              Some (Smt.Const ("len$" ^ name))
            end
            else None
          else None
        in
        let saved_free = !free_decls in
        (match smt_of ~resolve_var:rv ~resolve_measure:rm q with
         | Some qa when not (!free_used && !used <> []) ->
           let len_ds, len_asm =
             if !len_used then
               ([ ("len$" ^ name, Smt.SInt) ], [ Smt.Ge (Smt.Const ("len$" ^ name), Smt.IntLit 0) ])
             else ([], [])
           in
           ( len_ds @ List.map (fun c -> (c, Smt.SSet Smt.set_unknown_elem)) !used @ ds,
             (qa :: len_asm) @ asm,
             has_rec )
         | _ -> free_decls := saved_free; dropped := true; (ds, asm, has_rec))
      | Some sort_name ->
        let c = Smt.Const name in
        let ds = (name, adt_sort sort_name) :: ds in
        let rv n = if n = b || n = "_" then Some c else free_const n in
        let sort_of_var n =
          if n = name then Some (adt_sort sort_name) else List.assoc_opt n env
        in
        let rf n field =
          if n = b || n = "_" then select_record_field sort_name c field
          else
            match sort_of_var n with
            | Some (Smt.SData (sort, [])) when is_record_sort sort ->
              Option.bind (free_const n) (fun term -> select_record_field sort term field)
            | _ -> None
        in
        let project_field = project_record_field sort_of_var in
        let rma m arg =
          if is_axiom_measure m then Some (Smt.App (m, [ arg ])) else None
        in
        (match smt_of ~resolve_var:rv ~resolve_measure:(fun _ _ -> None)
                 ~resolve_field:rf ~project_field ~resolve_measure_app:rma q with
         | Some qa -> (ds, qa :: asm, true)
         (* Predicate untranslatable: declare the const but don't set has_rec.
            Without a loaded assumption, scope_has_record would trigger the
            "SAT = definite error" path with an unconstrained cex — unsound. *)
         | None -> dropped := true; (ds, asm, has_rec)))
    ([], [], false) sc
  in
  (List.rev_append !free_decls ds, asm, has_rec, has_string, not !dropped)

(* Check one return-position tail against the declared return refinement.

   Returns TRUE only when the tail was POSITIVELY VERIFIED — i.e. the solver
   proved the predicate holds on this path.  Anything else (an unreflectable
   tail, an unreflectable predicate, an `unknown` from the solver, a refutation)
   returns false.  That verdict is what gates postcondition *propagation*
   (see [postcond_of]): only a proven postcondition is a true fact, so only a
   proven one may be assumed at call sites.

   [emit] (default true) controls diagnostics.  The verdict pre-pass runs with
   [~emit:false] so it cannot double-report; the in-walk [check_fn_post] runs
   with the default and is the single reporting site.  The repeated discharge
   is served from the content-addressed VC cache. *)
(* [scalar_env] gives the SCALAR SMT sort of body names whose declared type
   fixes one — the clause's `Bool` parameters.  [sc] only carries REFINED
   locals, so without this a bare `fn f(b : Bool) : {Bool | _ == true} do b end`
   would declare `b` at `Int` and use it as a Bool. *)
(* ── Callee contracts inside a postcondition check (plan step 2.5) ─────────
   A return refinement whose tail is a CALL (`go(xs, Nil)` in `reverse`) is
   provable from the callee's own postcondition, exactly as a call site uses
   it.  The lookup is a cell rather than a parameter because every entry point
   ([gate_unverified_posts], the walk, a local `fn`) already threads a
   different context; each installs a lookup that sees only PROVED contracts,
   since an unproved one assumed here would make a false postcondition
   provable. *)
let post_lookup : (string -> A.expr list -> (string * A.expr * string option) option) ref =
  ref (fun _ _ -> None)

let with_post_lookup lookup (f : unit -> 'a) : 'a =
  let saved = !post_lookup in
  post_lookup := lookup;
  Fun.protect ~finally:(fun () -> post_lookup := saved) f

(* Opaque record results use the call site's resolved declaration. The
   module walk installs this lookup over the gated signatures. *)
let record_post_lookup : (A.span -> A.expr list -> (string * A.expr * string) option) ref =
  ref (fun _ _ -> None)

(* ── The induction hypothesis (termination design §4.2, phase 3) ─────────
   A recursive call's own contract, assumed at that call while its function
   is being gated, is the induction hypothesis.  Decision D1: it is granted
   ONLY behind a termination certificate, and only at a call that passed
   rule (a) — the call is an intra-SCC edge of a certified SCC whose every
   reachable recursive SCC is certified too, the walk reached it, and every
   precondition obligation filed there was proved ([Refine_check]'s
   [ih_prepare] decides all of it, before the gate's IH rounds).

   Two channels, both keyed by the CALL's span (never by name: a name could
   be resolved differently by the termination graph and by this checker,
   and an IH read across that mismatch would lend one function's contract
   to another's call):
   - [ih_at]: the scalar/datatype return hypothesis, installed only while
     [gate_unverified_posts] checks one certified SCC's pending members
     together ([rounds]' atomic admission).  It answers the callee member's
     DECLARED (still unproved) contract, instantiated at the call's actuals;
   - [ih_spans]: every eligible span of the module, with whether its edge is
     a self-edge.  The self-call hypotheses that pre-date this design (Tier 2
     [ih_arg], the element return's [hyp_applies], a local `fn`'s
     [local_elem_hyp]) widen "a structural argument" to "or an eligible
     self-edge span".  Set by [Refine_check.check_module] and cleared when it
     returns, so no other entry point (the inference probes) ever sees a
     stale certificate. *)
let ih_at : (A.span -> string -> A.expr list -> (string * A.expr * string option) option) ref =
  ref (fun _ _ _ -> None)

let ih_spans : (A.span, bool * A.span) Hashtbl.t = Hashtbl.create 16

(* An eligible SELF-edge span whose graph callee is the unit declared at
   [callee] (its declaring name's span).  Every [ih_spans] consumer names
   the callee IT resolved the call to, so a graph/checker resolution
   mismatch (the graph tying the call to another declaration of the name)
   withholds the hypothesis instead of lending a contract across it
   (review fixes, defence in depth). *)
let ih_self_edge (sp : A.span) ~(callee : A.span) : bool =
  match Hashtbl.find_opt ih_spans sp with
  | Some (true, c) -> c = callee
  | _ -> false

(* The contract a call carries inside a postcondition check: the induction
   hypothesis at an eligible span, else the proved contract ([post_lookup]). *)
(* The module path of the definition being checked, set by the gate and the
   walk; [Refine_check]'s lemma machinery and [abstraction_measure] read it. *)
let lemma_prefix : string ref = ref ""

(* ── `@[abstraction(elts)]` (2026-11-08) ─────────────────────────────────
   A module's datatype [adt] -> (built-in set measure, the module's own
   measure standing for it, the declaring module path).  Inside that module
   (and only there) `elts(t)` of a term of [adt] means `set_elts(t)`: the
   contracts a Set's own functions state over `elts` are proved against the
   representation, while a caller elsewhere keeps the opaque, contract-only
   view.  Filled by [Refine_check] per module check. *)
let abstractions : (string, string * string * string) Hashtbl.t = Hashtbl.create 4

let abstraction_measure (m : string) (adt : string) : string option =
  match Hashtbl.find_opt abstractions adt with
  | Some (bm, am, modpath) when bm = m && modpath = !lemma_prefix && is_axiom_measure am -> Some am
  | _ -> None

let call_post (sp : A.span) (f : string) (args : A.expr list) =
  match !ih_at sp f args with Some r -> Some r | None -> !post_lookup f args

(* ── A scalar demand at a return tail (design 2026-10-18 element-flow
   follow-ups, phase 2; the hook specs/2026-10-18-fold-accumulator-invariants-design.md
   §3.1 builds on) ────────────────────────────────────────────────────────
   `fn go(o : Option({Int | _ > 0})) : {Int | _ > 0} do Option.unwrap_or(o, 1) end`:
   the tail is a call with no postcondition, so it never reflects, but the
   declared return may still hold of every value its callee can return
   ([Refine_check.scalar_demand], the same entry point a precondition's
   subject reaches through [call_ctx.demand]).  The post engine knows only the
   clause's parameters, so the hook is handed the tail's [path], the names
   bound on the way down to it ([tails_bound]'s [bound]) and the parameters,
   and builds its env from those.  A cell rather than a parameter for the
   reason [post_lookup] is one; set by [Refine_check] at module init, so the
   [gate_unverified_posts] pre-pass (which lives here) installs the same hook
   the walk does.  [`Na] leaves the tail's skip exactly as it was. *)
type tail_demand =
  path:(A.expr * bool) list -> bound:string list -> params:A.fn_param list -> sc:scope
  -> string * A.expr * string option -> A.expr -> [ `Na | `Proved | `Unproved of Obligation.reason ]

let no_tail_demand : tail_demand = fun ~path:_ ~bound:_ ~params:_ ~sc:_ _ _ -> `Na

let tail_demand : tail_demand ref = ref no_tail_demand

let with_tail_demand (d : tail_demand) (f : unit -> 'a) : 'a =
  let saved = !tail_demand in
  tail_demand := d;
  Fun.protect ~finally:(fun () -> tail_demand := saved) f

(* The hook for a module context; [Refine_check] replaces the default. *)
let tail_demand_of :
    (root:string -> rctx -> (string, fn_sig option) Hashtbl.t -> tail_demand) ref =
  ref (fun ~root:_ _ _ -> no_tail_demand)

(* [sg]'s postcondition instantiated at [args], in the caller's namespace
   (the same rule [postcond_of] applies to a resolved callee). *)
let ret_instance (sg : fn_sig) (args : A.expr list) : (string * A.expr * string option) option =
  match sg.ret with
  | None -> None
  | Some (b, p) -> (
    match classify_pred b sg.param_names p with
    | Closed -> Some (b, p, sg.ret_sort)
    | Unusable -> None
    | Relational ps ->
      let env =
        List.mapi (fun i n -> (n, List.nth_opt args i)) sg.param_names
        |> List.filter_map (function "_", _ | _, None -> None | n, Some a -> Some (n, a))
      in
      if List.for_all (fun q -> List.mem_assoc q env) ps then
        let b, p = binder_apart b p in
        Some (b, subst_params env p, sg.ret_sort)
      else None)

(* The conjuncts of a predicate, so one untranslatable conjunct of a callee's
   contract drops only itself. *)
let rec pred_conjuncts (e : A.expr) : A.expr list =
  match e with
  | A.EApp (A.EVar { A.txt = "&&"; _ }, [ a; b ], _) -> pred_conjuncts a @ pred_conjuncts b
  | _ -> [ e ]

(* ── A diverging tail (2026-11-08) ─────────────────────────────────────
   `panic(..)`, `todo(..)`, `unreachable(..)`, `exit(..)` never return, so a
   return refinement — a claim about the value returned — holds of that path
   vacuously: partial correctness, the reading every postcondition here has
   (an aborting call is the panic surface's business, not the contract's).
   The HAMT's out-of-range child index panics, and that arm used to make the
   whole function's contract an unreflectable subject. *)
let diverging_tail (e : A.expr) : bool =
  match e with
  | A.EApp (A.EVar { A.txt; _ }, _, _) -> List.mem txt measure_partial_calls
  | _ -> false

(* Who a checked return contract belongs to when it is not the function's own
   declared return type.  The actor `@invariant` check ([Refine_check]'s
   `DActor` arm) states `init` and each handler as a function returning the
   state under `{v : <Actor> | inv(v)}`, and a failure must read as the
   invariant's, in the user's own spelling, never as a return type the program
   does not contain.  [None]: the ordinary wording. *)
type post_subject = {
  ps_headline : string;   (* "`Counter`'s handler `Inc` does not preserve its `@invariant`." *)
  ps_requires : string;   (* "The invariant requires" *)
  ps_what : string;       (* "`Counter`'s `@invariant` `p` after handler `Inc`", for `cap verified` *)
  ps_pred : string;       (* the predicate as written *)
  ps_note : string;
  ps_after : ((string * string) list -> string option) option;
  ps_rename : (string * string) list;
  (* Names the check introduced, shown as the user wrote them: a handler
     parameter renamed apart from a field (`count_arg` -> `count`). *)
  (* A handler guarantee's: given a counterexample model, the state the
     handler returns from it, rendered, so the message shows both states. *)
}

let post_subject : post_subject option ref = ref None

let with_post_subject (s : post_subject) (f : unit -> 'a) : 'a =
  let saved = !post_subject in
  post_subject := Some s;
  Fun.protect ~finally:(fun () -> post_subject := saved) f

(* A return-contract violation's message and note.  [rest] is what follows
   the predicate: "", a model block, or "\n\nbut f(x) returns y.". *)
let post_violation ~(fn_name : string option) ~(pred : string) (rest : string)
  : string * string list =
  match !post_subject with
  | Some s ->
    (Printf.sprintf "%s\n\n%s:\n\n    %s%s" s.ps_headline s.ps_requires s.ps_pred rest,
     [ s.ps_note ])
  | None ->
    let prefix =
      match fn_name with
      | Some n -> Printf.sprintf "`%s` does not satisfy" n
      | None -> "The return value does not satisfy"
    in
    (Printf.sprintf
       "%s its return type constraint on all code paths.\n\nThe return type requires:\n\n    %s%s"
       prefix pred rest,
     [ Printf.sprintf "Every branch must produce a return value satisfying `%s`." pred ])

(* Does the query apply a reflected logic symbol ([Reflect_state.is_instance])? *)
let applies_reflected (vc : Smt.vc) : bool =
  let rec walk (t : Smt.term) =
    (match t with Smt.App (f, _) -> Reflect_state.is_instance f | _ -> false)
    || List.exists walk (Smt.children t)
  in
  List.exists walk (vc.Smt.goal :: vc.Smt.assumptions)

let check_post_stage ~root errctx ~span ?(record_sort : string option = None)
    ?(scalar_env : (string * Smt.sort) list = [])
    ?(fn_name : string option = None) ?(emit = true) ?(record = true)
    ?(fn_params : (string * A.ty option) list = [])
    ?(string_ret = false)
    ?(list_ret = false)
    ?(demand : (A.expr -> [ `Na | `Proved | `Unproved of Obligation.reason ]) option)
    ?(shown : A.expr option)
    ?(ret_scalar : Smt.sort option)
    ?(let_calls : (string * A.expr) list = [])
    ?(opaque_tail = false)
    (sc : scope) (binder : string) (ret_pred : A.expr)
    ((path, tail_e) : (A.expr * bool) list * A.expr) : bool =
  (* Mirrors [check_call]'s [note]: every exit records an outcome, so a return
     refinement that checks nothing is distinguishable from one that passes.
     [record] (NOT [emit]) gates whether this fires at all — [check_fn_post_verdict]
     is invoked twice per refined-return function, once from the
     [gate_unverified_posts] pre-pass with [~emit:false] and once from the walk
     with [emit = true]; both calls are threaded here as [~record:emit] by the
     caller, so only the emitting (reporting) run ever records, and the same
     postcondition is never counted twice. *)
  let proof_query = ref None and replay = ref None and contract_facts = ref [] in
  let capture = record && !March_refine.Solver.proof_diagnostics && not (is_stdlib_source_file span.A.file) in
  let note verdict =
    (* `@[trusted]` accepts a SKIP as an assertion rather than escalating it —
       mirrors [check_call]'s [note] exactly, including running before the
       verdict is recorded/escalated, so the ledger and the diagnostic agree.
       A [Violated] is untouched: a predicate the solver proved can never hold
       is a bug in the annotation, not an incompleteness [@[trusted]] waves
       through. *)
    let verdict =
      match verdict with
      | Obligation.Skipped _ when !trusted_fn -> Obligation.Trusted
      | _ -> verdict
    in
    if record then begin
      let detail =
        if capture || Proof_trust.probing () then
          Some { Obligation.subject = Some (March_typecheck.Typecheck_types.span_of_expr
                   (Option.value ~default:tail_e shown));
                 facts = (if capture then proof_source_facts sc path @ List.rev !contract_facts else []);
                 queries = Option.to_list !proof_query; replay = !replay }
        else None
      in
      Obligation.record ?detail
        { Obligation.span; callee = Option.value ~default:"" fn_name
        ; predicate = pred_str ret_pred; verdict; kind = Obligation.Postcondition; inst = None }
    end;
    (* `cap verified` escalates an undischarged POSTCONDITION exactly as
       [check_call] escalates an undischarged precondition — the last place a
       fact was granted without obliging anyone.  Gated on [record] (which
       [check_fn_post_verdict] threads as [~record:emit]) so only the emitting
       run escalates: the [gate_unverified_posts] pre-pass calls this with
       [~record:false] purely to decide propagation, and must never also
       report — that would print the same contract's failure twice. *)
    match verdict with
    | Obligation.Skipped r when !strict_verified && record ->
      let fn_label = match fn_name with Some n -> n | None -> "<anonymous>" in
      let remedy =
        "note: strengthen the return expression so the checker can see it \
         satisfies this contract, rewrite the predicate into the fragment the \
         checker supports, or remove `cap verified` from this module — it asks \
         for every obligation to be discharged"
      in
      let what =
        match !post_subject with
        | Some s -> s.ps_what
        | None -> Printf.sprintf "return type constraint `%s` on `%s`" (pred_str ret_pred) fn_label
      in
      Err.error ~code:Err.Code.refinement_unverified errctx ~span
        (Printf.sprintf
           "`cap verified` module: cannot verify %s (%s: %s)\n%s"
           what (Obligation.reason_name r)
           (Obligation.reason_detail r) remedy)
    | _ -> ()
  in
  (* Obligation the solver never sees (unreflectable tail or predicate):
     probe the fixed small-value battery through the interpreter.  A
     confirmed, admissible, shrunk witness reports exactly like the
     model-confirmed case; anything else leaves the skip untouched.
     Emitting pass only — the pre-pass treats the verdict as unproven
     either way. *)
  let enum_witness_error () : bool =
    if not emit then false
    else
      match fn_name with
      | None -> false
      | Some fname ->
        (match
           Witness.confirm_enumerative ~fn_name:fname ~fn_params ~binder ~ret_pred
         with
         | Some (args, ret) ->
           (match Witness.render_call fname args, Witness.render_value ret with
            | Some call, Some ret_str ->
              replay := Some (Printf.sprintf "%s returns %s" call ret_str);
              let pred = pred_str ret_pred in
              let msg, notes =
                post_violation ~fn_name:(Some fname) ~pred
                  (Printf.sprintf "\n\nbut %s returns %s." call ret_str)
              in
              Err.report errctx
                { March_errors.Errors.severity = March_errors.Errors.Error
                ; span; message = msg; labels = []
                ; notes; code = March_errors.Errors.Code.return_refinement_violated; fix = None };
              true
            | _ -> false)
         | None -> false)
  in
  let base_decls, base_assume, scope_has_record, scope_has_string, scope_complete =
    scope_facts ~env:scalar_env sc
  in
  let decls = ref base_decls and assume = ref base_assume in
  (* String literals, for a String RETURN ([string_ret]): the tail `"a"` and
     the predicate's `"a"` must meet on ONE constant, minted here exactly as
     [check_call]'s [str_lit_const] mints it — an indexed `$strN` at the `Str`
     sort, its byte length pinned, distinct from every literal already seen.
     [uses_string] attaches the string preamble when any was minted, the same
     "only when actually used" discipline [scope_has_string] follows. *)
  let str_lit_tbl : (string, string) Hashtbl.t = Hashtbl.create 4 in
  let uses_string = ref false in
  let str_lit_const (s : string) : Smt.term option =
    if not (string_len_available ()) then None
    else
      match Hashtbl.find_opt str_lit_tbl s with
      | Some c -> Some (Smt.Const c)
      | None ->
        let c = Printf.sprintf "$str%d" (Hashtbl.length str_lit_tbl) in
        Hashtbl.replace str_lit_tbl s c;
        uses_string := true;
        decls := (c, Smt.sdata str_sort) :: !decls;
        assume :=
          Smt.Eq (Smt.App (strlen_fn, [ Smt.Const c ]), Smt.IntLit (String.length s)) :: !assume;
        Hashtbl.iter
          (fun s' c' -> if s' <> s then assume := Smt.Ne (Smt.Const c, Smt.Const c') :: !assume)
          str_lit_tbl;
        (* Stage 2: the same literal in a reflected body (D9). *)
        if !Reflect_state.arm_on then
          assume := Smt.Eq (Smt.Const c, Smt.App (Reflect_state.str_lit_sym s, [])) :: !assume;
        Some (Smt.Const c)
  in
  (* Scope names already declared into the `Str` sort by [scope_facts].  Both
     [var_const] and [resolve_measure] must agree with that sort, or the VC
     declares one symbol at two sorts and Z3 rejects the whole query. *)
  let is_str_scope name =
    List.exists (fun (n, (_, _, sort)) -> n = name && sort = Some str_sort) sc
  in
  let post_measure_ctr = ref 0 in
  (* Set when resolve_measure_app emits App(m, arg) — the VC then needs the full
     measure preamble (axioms + datatypes).  False => type_preamble only suffices
     (no quantified axioms → Z3 answers sat/unsat without returning `unknown`). *)
  let needs_axiom_preamble = ref false in
  (* The sort a body name is declared at: the refined-local scope decides first
     (it has already declared the name in [scope_facts]), then the declared-type
     environment, then the historical default of `Int`. *)
  let scalar_of name =
    match List.assoc_opt name sc with
    | Some (_, _, m) when scalar_sort_of_marker m <> None -> scalar_sort_or_int m
    (* A refined RECORD entry ([scope_facts] declared it at its datatype
       sort): a bare mention, the tail `state` of a function or handler that
       returns its record parameter unchanged, is that same constant.  It used
       to be re-declared at `Int`, a two-sort declaration and a
       `sort-conflict` skip. *)
    | Some (_, _, Some s) when is_record_sort s -> adt_sort s
    | Some _ -> Smt.SInt
    | None -> (match List.assoc_opt name scalar_env with Some s -> s | None -> Smt.SInt)
  in
  (* Set when a name is declared at a record sort taken from [scalar_env] (an
     unrefined record parameter, read bare or through a field): the VC then
     needs the datatype preamble, as a refined record scope entry does. *)
  let env_record_used = ref false in
  let var_const name =
    if is_str_scope name then Some (Smt.Const name)
    else begin
      let srt = scalar_of name in
      (match srt with Smt.SData (n, []) when is_record_sort n -> env_record_used := true | _ -> ());
      decls := (name, srt) :: !decls;
      Some (Smt.Const name)
    end
  in
  (* `p.x` for a parameter declared at a record sort in [scalar_env] and not in
     the refined scope: the record's selector over the parameter's constant,
     the construction [scope_field_resolver] uses for a refined one. *)
  let env_field_resolver varname fname =
    if List.mem_assoc varname sc then None
    else
      match List.assoc_opt varname scalar_env with
      | Some (Smt.SData (n, [])) when is_record_sort n ->
        (match make_field_resolver varname n (Smt.Const varname) varname fname with
         | Some _ as t -> ignore (var_const varname); t
         | None -> None)
      | _ -> None
  in
  let resolve_measure m name =
    (* `len` over a String-sorted scope name is the string `len`, applied to the
       very constant scope_facts declared — so the param's own predicate and the
       return predicate talk about the same length. *)
    if m = "len" && string_len_available () && is_str_scope name then
      Some (Smt.App (strlen_fn, [ Smt.Const name ]))
    (* `elts(xs)` over a body name: one set constant per name, at the
       placeholder element sort [resolve_set_sorts] settles.  No `>= 0`. *)
    else if is_builtin_set_measure m || is_set_measure m then begin
      let nm = m ^ "$" ^ name in
      decls := (nm, Smt.SSet Smt.set_unknown_elem) :: !decls;
      Some (Smt.Const nm)
    end
    else
      let c = Smt.Const (m ^ "$" ^ name) in
      decls := (m ^ "$" ^ name, Smt.SInt) :: !decls;
      if is_nonneg_measure m then assume := Smt.Ge (c, Smt.IntLit 0) :: !assume;
      Some c
  in
  (* Handle measure applications where the argument is a non-variable expression
     (e.g. len(v.history) where v.history resolves to a concrete list term).
     - "len" on a concrete list: evaluated by concrete_len; avoids Z3 quantifier axioms
     - axiom measures (user @[measure]): OCaml-level evaluation first (avoids forall
       quantifiers that cause Z3 `unknown`); falls back to App(m,[arg]) for non-concrete
     - other: introduce a fresh symbolic constant with non-negativity if applicable *)
  let resolve_measure_app m arg_term =
    if is_builtin_set_measure m then
      (* A literal is folded by [smt_of_r] before this is consulted; anything
         else is an opaque list/map, hence a fresh unconstrained set. *)
      match if m = elts_measure then concrete_elts arg_term else None with
      | Some t -> Some t
      | None ->
        incr post_measure_ctr;
        let nm = Printf.sprintf "%s$app%d" m !post_measure_ctr in
        decls := (nm, Smt.SSet Smt.set_unknown_elem) :: !decls;
        Some (Smt.Const nm)
    else if m = "len" then
      match concrete_len arg_term with
      | Some n -> Some (Smt.IntLit n)
      | None ->
        incr post_measure_ctr;
        let nm = Printf.sprintf "len$app%d" !post_measure_ctr in
        decls := (nm, Smt.SInt) :: !decls;
        assume := Smt.Ge (Smt.Const nm, Smt.IntLit 0) :: !assume;
        Some (Smt.Const nm)
    else if is_axiom_measure m then
      (match concrete_measure_app m arg_term with
       | Some n -> Some (Smt.IntLit n)
       | None ->
         (* Concrete evaluation failed — fall back to App(m, arg) and tell the
            preamble builder that the VC needs quantified axioms. *)
         needs_axiom_preamble := true;
         Some (Smt.App (m, [ arg_term ])))
    else begin
      incr post_measure_ctr;
      let nm = Printf.sprintf "%s$app%d" m !post_measure_ctr in
      decls := (nm, Smt.SInt) :: !decls;
      if is_nonneg_measure m then assume := Smt.Ge (Smt.Const nm, Smt.IntLit 0) :: !assume;
      Some (Smt.Const nm)
    end
  in
  let ordinary_field varname field =
    match List.assoc_opt varname sc with
    | Some (_, _, Some sort) when is_record_sort sort ->
      select_record_field sort (Smt.Const varname) field
    | _ -> env_field_resolver varname field
  in
  let sort_of_var name = List.assoc_opt name !decls in
  let project_field = project_record_field sort_of_var in
  let record_results = Hashtbl.create 4 in
  (* C1's let form ([tails_let_calls]): a body name bound by `let r =
     f(args)` and still in force at this tail is a fresh `f$let<N>` carrying
     [f]'s PROVED (or `@[assume]`d) return, instantiated at [args] in this
     body's namespace and read conjunct by conjunct, exactly as [scalar_call]
     reads a bare call tail.  [post_lookup] answers only proved contracts and
     the [gate_unverified_posts] fixpoint admits one only once it is proved,
     so neither a self-call nor a cycle sees its own unproved return.  No
     contract (or one at a non-scalar sort): the name stays the plain
     unconstrained constant it always was.  Memoised, so every mention (the
     tail, a path condition, a chained `let`'s argument) is one constant;
     [let_in_progress] stops a cycle, which [tails_let_calls] already rules
     out.  Shadows [var_const] for everything below. *)
  let plain_var_const = var_const in
  let let_memo : (string, Smt.term option) Hashtbl.t = Hashtbl.create 4 in
  let let_in_progress = ref [] in
  let let_ret_ctr = ref 0 in
  let rec var_const name =
    if is_str_scope name then plain_var_const name
    else
      match let_call_const name with
      | Some t -> Some t
      | None -> plain_var_const name
  and let_call_const name : Smt.term option =
    match List.assoc_opt name let_calls with
    | None -> None
    | Some _ when List.mem name !let_in_progress -> None
    | Some rhs ->
      (match Hashtbl.find_opt let_memo name with
       | Some t -> t
       | None ->
         let_in_progress := name :: !let_in_progress;
         let t =
           match rhs with
           | A.EApp (A.EVar { A.txt = f; _ }, cargs, csp) when not (is_measure_app f) -> (
             match record_call_const csp f cargs with
             | Some _ as result -> result
             | None ->
             match call_post csp f cargs with
             | Some (b, q, m) -> (
               match scalar_sort_of_marker m with
               | Some srt ->
                 let rec fresh () =
                   incr let_ret_ctr;
                   let nm = Printf.sprintf "%s$let%d" f !let_ret_ctr in
                   if List.exists (fun (n, _) -> n = nm) !decls then fresh () else nm
                 in
                 let nm = fresh () in
                 let c = Smt.Const nm in
                 decls := (nm, srt) :: !decls;
                 let rv n = if n = b || n = "_" then Some c else var_const n in
                 (* A measure of the returned scalar means nothing. *)
                 let rm mm n = if n = b || n = "_" then None else resolve_measure mm n in
                 List.iter
                   (fun conj ->
                     match
                       smt_of ~resolve_var:rv ~resolve_measure:rm ~resolve_measure_app
                         ~resolve_str_lit:str_lit_const conj
                     with
                     | Some t -> assume := t :: !assume
                     | None -> ())
                   (pred_conjuncts q);
                 Some c
               | None -> None)
             | None -> None)
           | _ -> None
         in
         let_in_progress := List.filter (fun n -> n <> name) !let_in_progress;
         Hashtbl.replace let_memo name t;
         t)
  and body_field name field =
    match let_call_const name with
    | Some t -> project_field t field
    | None -> ordinary_field name field
  and record_call_const span callee args =
    match Hashtbl.find_opt record_results span with
    | Some term -> Some term
    | None ->
      match !record_post_lookup span args with
      | None -> None
      | Some (binder, predicate, sort) ->
        incr let_ret_ctr;
        let name = "$record_result$" ^ string_of_int !let_ret_ctr in
        let term = Smt.Const name in
        let is_result name = name = binder || name = "_" in
        Hashtbl.add record_results span term;
        decls := (name, adt_sort sort) :: !decls;
        env_record_used := true;
        let resolve_var name = if is_result name then Some term else var_const name in
        let resolve_field name field =
          if is_result name then select_record_field sort term field else body_field name field
        in
        let measure m name = if is_result name then None else resolve_measure m name in
        List.iter
          (fun conjunct ->
            match smt_of ~resolve_var ~resolve_measure:measure ~resolve_measure_app
                    ~resolve_field ~project_field ~resolve_str_lit:str_lit_const conjunct with
            | Some fact ->
              assume := fact :: !assume;
              if capture then
                contract_facts := Printf.sprintf "%s(%s) returns a result satisfying {%s | %s}"
                  callee (String.concat ", " (List.map pred_str args)) binder (pred_str conjunct) :: !contract_facts
            | None -> ())
          (pred_conjuncts predicate);
        Some term
  in
  (* A built-in list measure of a CALL: a constant carrying the callee's
     proved contract, conjunct by conjunct; a nested call in that contract
     (`elts(reverse(xs))`) recurses. *)
  let call_ctr = ref 0 in
  let rec measure_of_call (m0 : string) (f : string) (cargs : A.expr list) : Smt.term option =
    match !post_lookup f cargs with
    | None -> None
    | Some (b, q, _) ->
      incr call_ctr;
      let nm = Printf.sprintf "%s$%s%d" f (if m0 = "len" then "len" else "set") !call_ctr in
      let c = Smt.Const nm in
      if m0 = "len" then begin
        decls := (nm, Smt.SInt) :: !decls;
        assume := Smt.Ge (c, Smt.IntLit 0) :: !assume
      end
      else decls := (nm, Smt.SSet Smt.set_unknown_elem) :: !decls;
      let rv n = if n = b || n = "_" then None else var_const n in
      let rm m n = if n = b || n = "_" then (if m = m0 then Some c else None) else resolve_measure m n in
      let rmc m g gargs =
        if is_builtin_set_measure m || m = "len" then measure_of_call m g gargs else None
      in
      List.iter
        (fun conj ->
          match
            smt_of ~resolve_var:rv ~resolve_measure:rm ~resolve_measure_app
              ~resolve_str_lit:str_lit_const ~resolve_measure_call:rmc conj
          with
          | Some t -> assume := t :: !assume
          | None -> ())
        (pred_conjuncts q);
      Some c
  in
  (* Field resolver covering record-typed scope params: resolves `old.field` in
     the return expression via the SMT selector for the opaque param const. *)
  let scope_field_resolver = body_field in
  let scalar e =
    smt_of ~resolve_var:var_const ~resolve_measure ~resolve_measure_app
      ~resolve_field:scope_field_resolver ~project_field ~resolve_str_lit:str_lit_const e
  in
  let rec projected_result = function
    | A.EApp (A.EVar f, args, span) -> record_call_const span f.A.txt args
    | A.EField (receiver, field, _) ->
      Option.bind (projected_result receiver) (fun term -> project_field term field.A.txt)
    | _ -> None
  in
  let rec record_field sort e =
    match sort, e with
    | Smt.SData (name, []), A.ERecord (fields, _) when is_record_sort name ->
      reflect_record_literal name fields record_field
    | _ ->
      match scalar e with
      | Some t when term_fits_sort sort t -> Some t
      | Some t ->
        (match sort with
         | Smt.SData ("Elem", []) when record_term_sort sort_of_var t = Some sort -> Some t
         | Smt.SData (name, []) when is_record_sort name && record_term_sort sort_of_var t = Some sort -> Some t
         | Smt.SData (name, _) when !Reflect_state.arm_on ->
           (* The enclosing record fixes the instance of a reflected result
              such as `Queue.empty()`. Resolve the type arguments together
              with the call's signature when the query is sorted. *)
           let reflected_result =
             match t with
             | Smt.App (f, _) ->
               (match Reflect_state.sig_of f with
                | Some { fs_ret = Smt.SData (actual, _); _ } -> actual = name
                | _ -> false)
             | _ -> false
           in
           if reflected_result || record_term_sort sort_of_var t = Some sort then Some t else None
         | _ -> None)
      | None -> None
  in
  (* ── A CALL tail at a scalar return (C1, demand chains 2026-10-24) ──────
     `fn b(x : {Int | _ > 0}) : {Int | _ > 0} do a(x) end`: the tail is a
     fresh constant carrying the callee's contract, conjunct by conjunct,
     exactly as an argument `need_pos(a(x))` carries it at a call site
     ([Refine_resolve.reflect_scalar]).  [post_lookup] answers only PROVED
     (or `@[assume]`d) contracts: the [gate_unverified_posts] fixpoint admits
     a contract once it is proved, so a function whose tail calls itself, or
     a member of a cycle, never sees its own unproved return.  A relational
     contract arrives already instantiated at the actuals in this body's
     namespace ([postcond_of]); a conjunct naming something this query cannot
     reflect (a nested call) is dropped, which only loses the proof.  Only at
     the return's own scalar sort ([ret_scalar]): a contract at any other
     sort says nothing about this value. *)
  let call_post_ctr = ref 0 in
  let call_at (srt : Smt.sort) (e : A.expr) : Smt.term option =
    match e with
    | A.EApp (A.EVar { A.txt = f; _ }, cargs, csp)
      when (not (List.mem f predicate_operators)) && not (is_measure_app f) -> (
      match call_post csp f cargs with
      | Some (b, q, m) when scalar_sort_of_marker m = Some srt ->
        (* `f$ret<N>`, the spelling a counterexample renders as "f() can
           return v" ([render_model_entry]); N skips any name already
           declared in this query. *)
        let rec fresh () =
          incr call_post_ctr;
          let nm = Printf.sprintf "%s$ret%d" f !call_post_ctr in
          if List.exists (fun (n, _) -> n = nm) !decls then fresh () else nm
        in
        let nm = fresh () in
        let c = Smt.Const nm in
        decls := (nm, srt) :: !decls;
        let rv n = if n = b || n = "_" then Some c else var_const n in
        (* A measure of the returned scalar means nothing; refuse it rather
           than mint a `m$_` shared with any other spelling of `_`. *)
        let rm mm n = if n = b || n = "_" then None else resolve_measure mm n in
        List.iter
          (fun conj ->
            match
              smt_of ~resolve_var:rv ~resolve_measure:rm ~resolve_measure_app
                ~resolve_field:scope_field_resolver ~resolve_str_lit:str_lit_const conj
            with
            | Some t -> assume := t :: !assume
            | None -> ())
          (pred_conjuncts q);
        Some c
      | _ -> None)
    | _ -> None
  in
  let scalar_call (e : A.expr) : Smt.term option =
    match ret_scalar with Some srt -> call_at srt e | None -> None
  in
  (* ── Rule (b): a call NESTED in a scalar tail (termination design §4.2,
     F8) ─────────────────────────────────────────────────────────────────
     `n + sum_to(n - 1)`: the tail is not a bare call, so [scalar_call] does
     not apply, and [scalar] has no arm for a call.  Each call sub-term
     whose contract [call_post] answers becomes a fresh `f$ret<N>` carrying
     that contract conjunct by conjunct, exactly as [scalar_call] reads a
     bare tail.  Tried only after [scalar] and [scalar_call] both failed, so
     no tail that reflected before changes its query.
     Sound for the reason [scalar_call] is: March is call-by-value with
     strict `&&`/`||` (F11) and [smt_of] has no conditional, so every call
     under these operators WAS evaluated when the tail's value exists, and
     its result satisfies its proved (or IH-certified) contract.  Each
     occurrence is its own constant: two calls of one function need not
     return the same value.  Only strict operators and call arguments are
     descended into; a measure, a tester or anything else is left whole. *)
  let strict_ops =
    [ "+"; "-"; "*"; "/"; "%"; "negate"; "not"; "&&"; "||"; "=="; "!="; "<"; "<="; ">"; ">=" ]
  in
  let scalar_nested (e : A.expr) : Smt.term option =
    match ret_scalar with
    | None -> None
    | Some _ ->
      let minted : (string, Smt.term) Hashtbl.t = Hashtbl.create 4 in
      let rv n = match Hashtbl.find_opt minted n with Some c -> Some c | None -> var_const n in
      let staged_decls = ref [] and staged_assume = ref [] in
      let rec rw (e : A.expr) : A.expr =
        match e with
        | A.EApp ((A.EVar { A.txt = f; _ } as fv), cargs, sp) when List.mem f strict_ops ->
          A.EApp (fv, List.map rw cargs, sp)
        | A.EApp ((A.EVar { A.txt = f; _ } as fv), (_ :: _ as cargs), csp)
          when (not (is_predicate_operator f)) && (not (is_measure_app f))
               && ctor_of_tester f = None && not (List.mem f !current_abstracts) -> (
          let cargs = List.map rw cargs in
          match call_post csp f cargs with
          | Some (b, q, m) -> (
            match scalar_sort_of_marker m with
            | Some srt ->
              let rec fresh () =
                incr call_post_ctr;
                let nm = Printf.sprintf "%s$ret%d" f !call_post_ctr in
                if List.exists (fun (n, _) -> n = nm) (!decls @ !staged_decls) then fresh () else nm
              in
              let nm = fresh () in
              let c = Smt.Const nm in
              staged_decls := (nm, srt) :: !staged_decls;
              Hashtbl.replace minted nm c;
              let rv' n = if n = b || n = "_" then Some c else rv n in
              let rm mm n = if n = b || n = "_" then None else resolve_measure mm n in
              List.iter
                (fun conj ->
                  match
                    smt_of ~resolve_var:rv' ~resolve_measure:rm ~resolve_measure_app
                      ~resolve_field:scope_field_resolver ~resolve_str_lit:str_lit_const conj
                  with
                  | Some t -> staged_assume := t :: !staged_assume
                  | None -> ())
                (pred_conjuncts q);
              A.EVar { A.txt = nm; A.span = csp }
            | None -> A.EApp (fv, cargs, csp))
          | None -> A.EApp (fv, cargs, csp))
        | _ -> e
      in
      let e' = rw e in
      if Hashtbl.length minted = 0 then None
      else
        match
          smt_of ~resolve_var:rv ~resolve_measure ~resolve_measure_app
            ~resolve_field:scope_field_resolver ~resolve_str_lit:str_lit_const e'
        with
        | Some t ->
          (* Commit the minted constants only for a tail that now reflects:
             a failed attempt leaves the query exactly as it was. *)
          decls := !staged_decls @ !decls;
          assume := !staged_assume @ !assume;
          Some t
        | None -> None
  in
  let tail_term_opt =
    match record_sort with
    | Some sort_name ->
      (match tail_e with
       | A.ERecord (fields, _) -> reflect_record_literal sort_name fields record_field
       (* `{ r with f: e }` over a NAMED record [r]: the literal whose
          unnamed fields are `r.g`, so an actor handler's usual tail (and a
          plain function's) reflects.  Only a variable base: a call base
          would mint a fresh constant per projected field, so the fields of
          one value could disagree in a model, and with a record in scope a
          model is reported as a violation ([violated] below). *)
       | A.ERecordUpdate ((A.EVar _ as base), upd, usp) ->
         (match Hashtbl.find_opt adt_ctors sort_name with
          | Some [ ctor ] ->
            (match Hashtbl.find_opt ctor_field_names ctor with
             | Some names
               when List.for_all (fun ((n : A.name), _) -> List.mem n.A.txt names) upd ->
               let fields =
                 List.map
                   (fun f ->
                     match List.find_opt (fun ((n : A.name), _) -> n.A.txt = f) upd with
                     | Some fe -> fe
                     | None ->
                       let n = { A.txt = f; A.span = usp } in
                       (n, A.EField (base, n, usp)))
                   names
               in
               reflect_record_literal sort_name fields record_field
             | _ -> None)
          | _ -> None)
       | _ ->
         (match scalar tail_e with
          | Some _ as result -> result
          | None -> projected_result tail_e))
    (* A LIST tail is represented by its SET OF ELEMENTS, never by itself: a
       literal folds to a concrete set, a returned body name to that name's
       `elts$x` constant (the same symbol its own contract and `elts(x)` in
       the predicate resolve to).  A call or anything else is opaque and
       files the usual unreflectable-subject skip. *)
    | None when list_ret ->
      (match tail_e with
       | A.EVar { A.txt = x; _ } -> resolve_measure elts_measure x
       | A.ECon _ ->
         (* `Cons(h, t)` is `{h} ∪ elts(t)` whatever `t` is: a literal tail,
            a name (its `elts$t`), or a call whose contract gives its
            elements.  Folding only all-literal lists left `Cons(x, xs)` in
            an `if` branch an unreflectable subject. *)
         let rec ctor_elts (e : A.expr) : Smt.term option =
           match e with
           | A.ECon ({ A.txt = "Nil"; _ }, [], _) -> Some (Smt.SetEmpty Smt.set_unknown_elem)
           | A.ECon ({ A.txt = "Cons"; _ }, [ h; t ], _) -> (
             match scalar h, ctor_elts t with
             | Some ht, Some tt when ctor_view ht = None ->
               Some (Smt.SetUnion (Smt.SetSng (Smt.set_unknown_elem, ht), tt))
             | _ -> None)
           | A.EVar { A.txt = x; _ } -> resolve_measure elts_measure x
           | A.EApp (A.EVar { A.txt = f; _ }, cargs, _) -> measure_of_call elts_measure f cargs
           | _ -> None
         in
         (match Option.bind (scalar tail_e) concrete_elts with
          | Some _ as lit -> lit
          | None -> ctor_elts tail_e)
       | A.EApp (A.EVar { A.txt = f; _ }, cargs, _) -> measure_of_call elts_measure f cargs
       | _ -> None)
    | None when string_ret ->
      (* A String tail: a literal mints its constant; a String-sorted scope
         name (a parameter the scope already declared at `Str`) denotes
         itself; anything else goes through [scalar], whose string resolver
         reflects a literal in a larger expression and nothing else.  A
         string built by a call is opaque and files a recorded skip. *)
      (match tail_e with
       | A.ELit (A.LitString s, _) -> str_lit_const s
       | A.EVar { A.txt = x; _ } when is_str_scope x -> uses_string := true; Some (Smt.Const x)
       | _ -> scalar tail_e)
    | None ->
      (match scalar tail_e with
       | Some t -> Some t
       | None ->
         (match tail_e with
          | A.EField _ -> projected_result tail_e
          | _ -> (match scalar_call tail_e with Some t -> Some t | None -> scalar_nested tail_e)))
  in
  match tail_term_opt with
  | None when diverging_tail tail_e ->
    (* A tail that never returns a value satisfies any return contract. *)
    note Obligation.Proved;
    true
  | None ->
    (* This is the postcondition's SUBJECT failing, not the predicate: the
       TAIL expression (the return value) is what [scalar tail_e] could not
       reflect -- [ret_pred] itself is never even reached. Blaming the
       predicate here (as an earlier revision of this task did, per the
       brief's literal Step 4 text) is a false statement whenever the
       predicate is perfectly reflectable, e.g. a `g()` opaque-call tail
       under `{Int | _ > 0}`: `_ > 0` translates fine, `g()` does not. Mirrors
       [check_call]'s `self_display` guard (Task 2): [pred_str] falls back to
       the literal placeholder `<predicate>` for a tail it cannot render as
       source syntax (an `if`, a lambda, …); naming the return expression
       `<predicate>` would read as if that were the user's own spelling, so
       fall back to the function name instead when it does. *)
    let tail_display =
      (* The user's spelling, not a renamed-apart one ([rename_free]). *)
      let rendered = pred_str (Option.value shown ~default:tail_e) in
      if rendered <> "<predicate>" then Printf.sprintf "the return expression `%s`" rendered
      else
        Printf.sprintf "the return expression of `%s`"
          (Option.value ~default:"<anonymous>" fn_name)
    in
    (* A call tail with no postcondition: the declared return may still hold
       of every value its callee returns ([tail_demand]).  A refuted source
       stays a skip (design §3.4), unless the enumerative witness confirms a
       real failing call, exactly as before. *)
    (match (match demand with Some f -> f tail_e | None -> `Na) with
     | `Proved -> note Obligation.Proved; true
     | `Unproved r ->
       if enum_witness_error () then note Obligation.Violated
       else note (Obligation.Skipped r);
       false
     | `Na ->
       if enum_witness_error () then note Obligation.Violated
       else note (Obligation.Skipped (Obligation.Unreflectable_subject tail_display));
       false)
  | Some tail_term ->
    let resolve_field = match record_sort with
      | Some sort_name ->
        let rb = make_field_resolver binder sort_name tail_term in
        fun v f -> (match rb v f with Some _ as t -> t | None -> scope_field_resolver v f)
      | None -> scope_field_resolver
    in
    (* Under [list_ret] the binder denotes a LIST, which is not a term here;
       only its measures are.  A predicate using it bare is untranslatable. *)
    let resolve_var name =
      if name = binder || name = "_" then (if list_ret then None else Some tail_term)
      else var_const name
    in
    (* ── Body-namespace resolvers, for the PATH CONTEXT only ────────────────
       A path condition was collected from the function BODY, so every name in
       it is a body name — a parameter or a local — and denotes itself.  The
       return BINDER is not a body name at all: it exists only inside the
       refinement predicate, where it stands for the returned value.  Routing
       the path through [resolve_var] therefore re-points any body variable that
       happens to share the binder's spelling at the returned expression:

         fn f(v : Int, k : Int) : {v : Int | v > 0} do
           if v < 0 do k else 1 end     -- the guard is about the PARAMETER `v`

       read through the binder, `v < 0` becomes `k < 0`, which makes `v > 0`
       (i.e. `k > 0`) definitely false and reports correct code.  This is the
       same caller/callee conflation already fixed for [check_call]'s path
       conditions (see [path_resolve_var] there).

       `_` is left pointing at the return term: it is not a legal variable in
       body code, so it can only have come from a predicate, and mapping it
       through [var_const] would declare a constant named `_`. *)
    let path_resolve_var name = if name = "_" then Some tail_term else var_const name in
    (* Same split for field selectors: `old.count` in a guard projects from the
       SCOPE's record parameter, not from the returned record. *)
    let path_resolve_field varname fname =
      if varname = "_" then resolve_field varname fname
      else scope_field_resolver varname fname
    in
    List.iter
      (fun (cond, negated) ->
        match
          smt_of ~vocab:(is_pattern_fact cond) ~resolve_var:path_resolve_var ~resolve_measure
            ~resolve_field:path_resolve_field ~project_field ~resolve_measure_app cond
        with
        | Some t -> assume := (if negated then Smt.Not t else t) :: !assume
        | None -> (
          (* `if f(args) do` (or `if not f(args)`): the guard WAS evaluated
             on the way here (call-by-value, F11), so its value is a fresh
             Bool carrying `f`'s proved contract, exactly as a bare call tail
             is read ([call_at]).  Without it `if member_fn(xs, x)` learned
             nothing, while `let m = member_fn(xs, x)` then `if m` did. *)
          let call, negated =
            match cond with
            | A.EApp (A.EVar { A.txt = "not"; _ }, [ c ], _) -> (c, not negated)
            | c -> (c, negated)
          in
          match call_at Smt.SBool call with
          | Some t -> assume := (if negated then Smt.Not t else t) :: !assume
          | None -> ()))
      path;
    (* `len(_)` over a String return is the string length of the returned
       term — the same `$strlen` a String parameter's own `len` reflects to
       ([resolve_measure] above) — not a fresh Int measure constant. *)
    let goal_resolve_measure m name =
      if string_ret && m = "len" && (name = binder || name = "_") && string_len_available ()
      then Some (Smt.App (strlen_fn, [ tail_term ]))
      (* `elts(_)` over a list return IS the tail's set term. *)
      else if list_ret && m = elts_measure && (name = binder || name = "_") then Some tail_term
      (* …and `len(_)` (a mixed `elts && len` contract) is the TAIL's length,
         not a fresh unconstrained constant: a returned name's own `len`
         constant, `1 + len(t)` per `Cons`, 0 for `Nil`, a call's proved
         contract.  Anything else keeps the fresh constant (weaker). *)
      else if list_ret && m = "len" && (name = binder || name = "_") then
        let rec len_of (e : A.expr) : Smt.term option =
          match e with
          | A.EVar { A.txt = x; _ } -> resolve_measure "len" x
          | A.ECon ({ A.txt = "Nil"; _ }, [], _) -> Some (Smt.IntLit 0)
          | A.ECon ({ A.txt = "Cons"; _ }, [ _; t ], _) ->
            Option.map (fun l -> Smt.Add (Smt.IntLit 1, l)) (len_of t)
          | A.EApp (A.EVar { A.txt = f; _ }, cargs, _) -> measure_of_call "len" f cargs
          | _ -> None
        in
        (match len_of tail_e with Some _ as r -> r | None -> resolve_measure m name)
      else resolve_measure m name
    in
    (match
       smt_of_r ~resolve_var ~resolve_measure:goal_resolve_measure ~resolve_field ~project_field
         ~resolve_measure_app ~resolve_str_lit:str_lit_const ret_pred
     with
     | Error e ->
       if enum_witness_error () then note Obligation.Violated
       else
         note
           (Obligation.Skipped
              (Obligation.Unreflectable_predicate (pred_str e, division_outside_fragment_hint e)));
       false
     | Ok goal ->
       let decls =
         List.fold_left (fun acc d -> if List.mem d acc then acc else d :: acc) [] !decls
       in
       if sort_conflict decls then (note (Obligation.Skipped Obligation.Sort_conflict); false)
       else
       (* See [check_call] for why the IEEE rewrite runs here, once the
          declarations — and hence which symbols are `Float64` — are final. *)
       let sort_of n = List.assoc_opt n decls in
       let is_float n = sort_of n = Some Smt.SFloat in
       let goal = fp_rewrite is_float goal in
       if not (float_wellsorted is_float goal && formula_wellsorted sort_of goal) then
         (note (Obligation.Skipped Obligation.Float_sort_gate); false)
       else
       let assumptions =
         List.filter_map
           (fun a ->
             let a = fp_rewrite is_float a in
             if float_wellsorted is_float a && formula_wellsorted sort_of a then Some a
             else None)
           !assume
       in
       (* Settle every sort the producers left open (or skip on a
          contradiction) before rendering: see [resolve_sorts]. *)
       match resolve_sorts decls goal assumptions with
       | None -> note (Obligation.Skipped Obligation.Sort_conflict); false
       | Some (decls, goal, assumptions, measure_instances) ->
       let assumptions = card_facts decls goal assumptions in
       let vc = { Smt.decls; assumptions; goal } in
       let str_pre = if scope_has_string || !uses_string then string_preamble else "" in
       let preamble = str_pre ^
         if record_sort <> None || scope_has_record || !env_record_used then
           (* When all measure apps were evaluated concretely (needs_axiom_preamble=false),
              skip the quantified-axiom measure_preamble.  The quantified forall axioms
              cause Z3 to return `unknown` for SAT queries even when the goal is trivial
              and measures no longer appear in it.  Type preamble alone suffices. *)
           let base = if !needs_axiom_preamble then record_vc_preamble () else type_only_preamble () in
           base ^ "\n"
           ^ query_instance_preamble ~declared:(str_pre ^ base) ~measures:!needs_axiom_preamble decls goal
               assumptions measure_instances
         (* A plain scalar return whose stage-2 query applies a reflected
            symbol (`{Int | _ == dbl(n)}`, the call only on the predicate
            side): that symbol's `declare-fun`.  Without it
            [Refine.well_formed] refused the query unsent and the contract
            stayed a skip (2026-11-06 todo).  Every other scalar query keeps
            its text. *)
         else if applies_reflected vc then
           query_instance_preamble ~declared:str_pre ~measures:false decls goal assumptions measure_instances
         else ""
       in
       let contains hay needle =
         let n = String.length needle and h = String.length hay in
         let rec at i = i + n <= h && (String.sub hay i n = needle || at (i + 1)) in
         at 0
       in
       let preamble =
         preamble
         ^ set_preamble ~elem_declared:(contains preamble "(declare-sort Elem 0)")
             ~str_declared:(str_pre <> "")
             ~measure_attached:((record_sort <> None || scope_has_record || !env_record_used) && !needs_axiom_preamble)
             vc
         (* Last: an abstract symbol's argument sort is declared above. *)
         ^ abstract_preamble vc
       in
       (* One abstract symbol at two sort tuples cannot be declared (multi-arg
          design §3a): refused, like any other sort conflict. *)
       if abs_sort_conflict vc then (note (Obligation.Skipped Obligation.Sort_conflict); false)
       else
       let first = Refine.discharge_reported ~capture ~root ~preamble vc in
       proof_query := !Refine.last_proof_query;
       (match first with
        | Refine.Verified -> note Obligation.Proved; true
        | first ->
          let emit_error () =
            if emit then begin
              ignore tail_e;
              let pred = pred_str ret_pred in
              let model = model_of first in
              let after_model = model in
              let model =
                match !post_subject with
                | Some { ps_rename = (_ :: _) as ren; _ } ->
                  List.map (fun (k, v) -> ((match List.assoc_opt k ren with Some k' -> k' | None -> k), v)) model
                | _ -> model
              in
              let after =
                match !post_subject with
                | Some { ps_after = Some f; _ } when after_model <> [] ->
                  (match f after_model with
                   | Some v -> "\n\nand the handler returns:\n\n    " ^ v
                   | None -> "")
                | _ -> ""
              in
              let msg, notes = post_violation ~fn_name ~pred (cx_block model ^ after) in
              Err.report errctx
                { March_errors.Errors.severity = March_errors.Errors.Error
                ; span; message = msg; labels = []
                ; notes; code = March_errors.Errors.Code.return_refinement_violated; fix = None }
            end
          in
          (* An executed-and-confirmed witness reports with the failing call
             itself rather than the raw model block. *)
          let emit_witness_error (args, ret) =
            if emit then begin
              let pred = pred_str ret_pred in
              match fn_name, Witness.render_value ret with
              | Some fname, Some ret_str ->
                (match Witness.render_call fname args with
                 | Some call ->
                   replay := Some (Printf.sprintf "%s returns %s" call ret_str);
                   let msg, notes =
                     post_violation ~fn_name ~pred
                       (Printf.sprintf "\n\nbut %s returns %s." call ret_str)
                   in
                   Err.report errctx
                     { March_errors.Errors.severity = March_errors.Errors.Error
                     ; span; message = msg; labels = []
                     ; notes; code = March_errors.Errors.Code.return_refinement_violated; fix = None }
                 | None -> emit_error ())
              | _ -> emit_error ()
            end
          in
          (* Whether this IS a violation is independent of [emit] — [emit_error]
             merely gates whether we tell the user; [note] below must still
             record the true verdict either way. *)
          let violated =
            (* [opaque_tail]: the tail or its path names a value the body
               bound that this query does not constrain (a `let` the walk did
               not inline), so a model is free to pick it and is no
               counterexample; only the all-inputs refutation below counts. *)
            (* An incompletely unfolded call can likewise take arbitrary
               values in a SAT model, even when the input record is concrete. *)
            if scope_has_record && scope_complete && not opaque_tail && Hashtbl.length record_results = 0
               && not (!Reflect_state.arm_on && !Reflect_state.fuel_pending) then
              (* With concrete record preconditions in scope, a SAT counterexample
                 satisfying those preconditions IS a real violation — report it.
                 Only when ALL of them were loaded ([scope_complete]): a model
                 that ignores an untranslated promise may be an input the
                 function's own signature rules out. *)
              (match first with Refine.Refuted _ -> emit_error (); true | _ -> false)
            else
              (match Refine.discharge ~root ~preamble { vc with Smt.goal = Smt.Not goal } with
               | Refine.Verified ->
                 (* A definite violation: the verdict is settled, so the model
                    is run only to SHOW it ("but bad(-1) returns -1."), the
                    way a confirmed refutation below is shown (plan 2026-11-02
                    §F4).  Uncharged: display must not move a later verdict. *)
                 (match fn_name, first with
                  | Some fname, Refine.Refuted model when emit ->
                    (match
                       Witness.uncharged (fun () ->
                           Witness.confirm_post ~fn_name:fname ~fn_params ~binder ~ret_pred ~model)
                     with
                     | Some witness -> emit_witness_error witness
                     | None -> emit_error ())
                  | _ -> emit_error ());
                 true
               | _ ->
                 (* Refuted-for-SOME-input: the positive discharge's model is a
                    candidate counterexample.  It only counts once the
                    interpreter confirms it (the VC drops unreflectable path
                    conditions, so a raw model can describe an unreachable
                    input).  Confirmation only runs on the emitting pass —
                    the [gate_unverified_posts] pre-pass already treats this
                    verdict as unproven either way. *)
                 (match fn_name, first with
                  | Some fname, Refine.Refuted model when emit ->
                    (match
                       Witness.confirm_post ~fn_name:fname ~fn_params ~binder
                         ~ret_pred ~model
                     with
                     | Some witness -> emit_witness_error witness; true
                     | None -> false)
                  | _ -> false))
          in
          (* Not [Verified] on the positive goal ⇒ not proven, whatever the
             refutation attempt said. *)
          if violated then note Obligation.Violated
          else note (Obligation.Skipped Obligation.Solver_undecided);
          false))

(* =================================================================
   §17 Postconditions by induction
   ================================================================= *)

(* ══ Tier 2: structural induction over a recursive function ═════════════════

   A RELATIONAL postcondition on a recursive function — `fn insert(t, x) :
   {Tree | size(_) == size(t) + 1}` — cannot be discharged by Z3 alone: Z3 does
   not do induction.  But full induction is not needed.  For a function that
   recurses structurally on one parameter it suffices to make the postcondition
   available as an ASSUMPTION at each recursive call whose argument is a proper
   component of the matched parameter — the induction hypothesis — and then
   discharge each arm separately against the measure's recursion equations:

     Leaf arm:        size(Node(Leaf,x,Leaf)) == size(Leaf) + 1
                      reduces via the axioms to 1 + 0 + 0 == 0 + 1.  No IH needed.
     Node(l,v,r) arm: size(Node(insert(l,x),v,r)) == size(t) + 1
                      needs size(insert(l,x)) == size(l) + 1 — the postcondition
                      instantiated at `l`, which IS structurally smaller.

   ── THE SOUNDNESS PROPERTY ────────────────────────────────────────────────
   The IH may be assumed ONLY at a recursive call whose recursion argument is
   structurally smaller than the matched parameter.  Assuming it at an arbitrary
   argument is circular — you would assume exactly what you are proving — and it
   fails in the DANGEROUS direction: a proven postcondition is ADDED to the
   assumption set that later call-site checks prove `¬goal` against, and adding
   assumptions makes a violation EASIER to prove.  An unsound IH therefore does
   not merely fail to help, it manufactures FALSE POSITIVES on correct code.
   [structural_subvars] is the gate, unchanged and unwidened — the same gate that
   makes `@[measure]` axiomatisation sound.

   The induction is on the matched parameter alone, so only the argument at THAT
   position must shrink; the IH is universally quantified over the others (an
   accumulator may grow freely).

   ── WHY THIS IS A SEPARATE PATH, AND WHY IT NEVER EMITS ────────────────────
   [check_post] handles Int and record returns.  A VARIANT-ADT return was
   previously inert: [return_refine_ext] returns None for it, so nothing at all
   happened.  This function occupies exactly that previously-inert case, so it
   cannot regress any existing verdict.  It is VERDICT-ONLY: it returns "proven"
   or "not proven" and never reports a diagnostic, so the definition side of a
   Tier 2 function stays silent no matter what the solver says.  Its observable
   effects are enabling PROPAGATION via [gate_unverified_posts] and — for the
   constructor-literal shape only — writing a [Postcondition] entry to the
   obligation ledger, so `--refine-report` can tell "attempted and proved" from
   "never looked at".  That write is gated on [~record], NOT on emission,
   because [check_fn_post_verdict] runs twice per refined-return function and
   the same postcondition must never be counted twice; this mirrors exactly
   what [check_post]'s own [record] parameter is for.

   Everything outside a narrow, recognised shape returns false (= not proven =
   skipped): several clauses, a clause guard, a catch-all arm, a nested pattern,
   a binder that shadows a parameter, a sort we cannot pin down.  Skipping costs
   completeness; guessing would cost correctness.

   Superseded in part since this was written: a refutation the interpreter
   reproduces IS reported ([settle_refutation]); every shape records its
   verdict; a body outside Shapes 1-2 is checked tail by tail without an IH
   (Shape 3); a declined signature records a named skip; and [record_tier2]
   escalates a skip under `cap verified` (2026-10-24).  A skip still emits
   nothing outside `cap verified`. *)

(* The SMT sort of a DECLARED March type; None when the checker has no model. *)
(* Reflection's two-stage discharge around a postcondition (§4.4); see
   [Refine_call.check_call].  A run that records nothing (the propagation
   pre-pass, [~record:false]) is judged by its answer instead. *)
let check_post ~root errctx ~span ?(record_sort : string option = None)
    ?(scalar_env : (string * Smt.sort) list = [])
    ?(fn_name : string option = None) ?(emit = true) ?(record = true)
    ?(fn_params : (string * A.ty option) list = [])
    ?(string_ret = false)
    ?(list_ret = false)
    ?(demand : (A.expr -> [ `Na | `Proved | `Unproved of Obligation.reason ]) option)
    ?(shown : A.expr option)
    ?(ret_scalar : Smt.sort option)
    ?(let_calls : (string * A.expr) list = [])
    ?(opaque_tail = false)
    (sc : scope) (binder : string) (ret_pred : A.expr)
    ((path, tail_e) : (A.expr * bool) list * A.expr) : bool =
  Reflect_stage.two_stage ~ok:Fun.id ~errctx (fun () ->
      check_post_stage ~root errctx ~span ~record_sort ~scalar_env ~fn_name ~emit ~record ~fn_params ~string_ret
        ~list_ret ?demand ?shown ?ret_scalar ~let_calls ~opaque_tail sc binder ret_pred (path, tail_e))

let rec smt_sort_of_ty (t : A.ty) : Smt.sort option =
  match t with
  | A.TyRefine (base, _, _) -> smt_sort_of_ty base
  | A.TyCon ({ A.txt = "Int"; _ }, []) -> Some Smt.SInt
  | A.TyCon ({ A.txt = "Bool"; _ }, []) -> Some Smt.SBool
  | A.TyCon ({ A.txt; _ }, targs) when Hashtbl.mem adt_ctors (adt_sort_name ~arity:(List.length targs) txt) ->
    Some (adt_sort (adt_sort_name ~arity:(List.length targs) txt))
  | _ -> None

(* Does datatype [adt] declare SOURCE constructor [ctor]?  ([ctor_k] is its
   SMT name there, 2026-11-02.) *)
let ctor_belongs (ctor : string) (adt : string) : bool = ctor_of_adt adt ctor <> None
let ctor_k (ctor : string) (adt : string) : string = Option.get (ctor_of_adt adt ctor)

(* The FULL solver-free acceptance test [check_post_induction] applies before
   it ever builds a VC: the outer shape match (a refined ADT-non-record
   return, one guardless clause), [classify_pred]'s usability filter, and the
   measure-preamble gate ("every sort this VC family mentions must already be
   declared by the measure preamble; otherwise the VC would reference an
   undeclared sort and z3 would answer with an `(error ...)` line -- the
   failure mode that desynchronises the shared solver channel."
   `--no-measure-axioms` empties the preamble, so this also disables Tier 2
   under that flag). Extracted so [Refine_audit.classify] can consult exactly
   what the checker consults, with no risk of drift, rather than duplicating
   the rule (see [refine_audit.ml]'s Return rule and Task 2's review, finding
   1). Everything here is a pattern match, a syntactic classifier, or a
   hashtable lookup; the first and only solver contact is [Refine.discharge],
   deep inside [check_tail] below, well past everything this function
   decides. Returns the destructured pieces the caller needs so nothing is
   computed twice. *)
(* A datatype Tier 2 can build queries over: one the measure preamble
   declares, or the built-in `List`, whose instances and structural `len`/`elts`
   each query declares itself (plan step 2.2). *)
let tier2_adt (adt : string) : bool = Hashtbl.mem measure_preamble_sorts adt || adt = list_adt

(* The internal structural measure a predicate's [m] means over a list, when it
   means one: `len` unless a user measure took that name, and `elts`. *)
let list_structure_measure (m : string) : string option =
  if m = "len" && not (is_axiom_measure "len") then Some list_len_measure
  else if m = elts_measure then Some list_elts_measure
  else None

let post_induction_shape (fd : A.fn_def)
  : (string * string * string list * A.expr * A.fn_clause * string list) option =
  match fd.A.fn_ret_ty, fd.A.fn_clauses with
  | Some (A.TyRefine ((A.TyCon (rn, rargs) as rbase), bnd, pred)), [ c ]
    when is_adt_base rbase && (not (is_record_base rbase)) && c.A.fc_guard = None -> (
    let ret_adt = adt_sort_name ~arity:(List.length rargs) rn.A.txt in
    let binder = binder_name bnd in
    let params = List.map param_name_of c.A.fc_params in
    match classify_pred binder params pred with
    | Unusable -> None
    | Closed when tier2_adt ret_adt ->
      Some (ret_adt, binder, params, pred, c, [])
    | Relational ps when tier2_adt ret_adt ->
      Some (ret_adt, binder, params, pred, c, ps)
    | Closed | Relational _ -> None)
  | _ -> None

(* Shape 2's scrutinee requirement: the matched parameter's DECLARED type is
   an ADT the measure preamble declares.  An unannotated parameter has a name
   ([param_name_of]) but no sort, and is not a Shape 2 match. *)
let induction_match_adt (c : A.fn_clause) (mparam : string) : string option =
  List.find_opt (fun fp -> param_name_of fp = mparam) c.A.fc_params
  |> (fun o -> Option.bind o param_ty_of)
  |> (fun o -> Option.bind o smt_sort_of_ty)
  |> function
  | Some (Smt.SData (madt, _)) when madt <> "Elem" && tier2_adt madt ->
    Some madt
  | _ -> None

(* Shape 2 under leading `if`s.  [if_leaves]: a body as the leaves of its
   leading `if` tree, each with the conditions reaching it, innermost first
   (the order [tails_bound] builds a path in).  [induction_if_match]: the
   body has at least one `if`, at least one leaf is a `match` on a parameter
   Shape 2 accepts, and every such leaf matches on the SAME parameter (one
   induction variable per obligation). *)
let rec if_leaves (path : (A.expr * bool) list) (e : A.expr) : ((A.expr * bool) list * A.expr) list =
  match e with
  | A.EIf (c, t, el, _) -> if_leaves ((c, false) :: path) t @ if_leaves ((c, true) :: path) el
  | A.EBlock ([ e ], _) -> if_leaves path e
  | e -> [ (path, e) ]

let induction_if_match (c : A.fn_clause) (params : string list) (body : A.expr) :
    (string * string * ((A.expr * bool) list * A.expr) list) option =
  match if_leaves [] body with
  | [] | [ _ ] -> None
  | leaves -> (
    let matched =
      List.filter_map
        (function
          | _, A.EMatch (A.EVar sv, _, _) when List.mem sv.A.txt params ->
            Option.map (fun madt -> (sv.A.txt, madt)) (induction_match_adt c sv.A.txt)
          | _ -> None)
        leaves
    in
    match List.sort_uniq compare matched with
    | [ (mparam, madt) ] -> Some (mparam, madt, leaves)
    | _ -> None)

(* ── `let` in induction bodies (plan step 4.1) ────────────────────────────
   Tier 2 reads a body as constructors, calls and a match, so a `let` hides
   its value: `let new_r = make_node(lr, k, r); make_node(ll, lk, new_r)`.
   [inline_lets] substitutes each simple `let x = e` into the rest of its
   block, which is exactly the value the tail computes.  It is conservative:
   a later binder of `x` or of a name free in `e` would capture, and a node
   this substitution does not understand might bind names, so either gives
   [None] and the body is used as written (the tail is then not attempted,
   as before).  Leading local `fn`s are dropped here; their contracts reach
   the body through [post_lookup]. *)
let rec expr_vars (acc : string list) (e : A.expr) : string list option =
  let fold acc es =
    List.fold_left (fun acc x -> Option.bind acc (fun acc -> expr_vars acc x)) (Some acc) es
  in
  match e with
  | A.EVar { A.txt; _ } -> Some (txt :: acc)
  | A.ELit _ -> Some acc
  | A.EApp (f, args, _) -> fold acc (f :: args)
  | A.ECon (_, es, _) | A.ETuple (es, _) | A.EAtom (_, es, _) | A.EBlock (es, _) -> fold acc es
  | A.EField (r, _, _) | A.EAnnot (r, _, _) | A.EAssert (r, _) -> expr_vars acc r
  (* Record literals and updates: a record-returning body (an actor handler,
     a state builder) binds a field's value in a `let` as often as a scalar
     one does.  Unmodelled, [inline_lets] gave up and the tail was checked
     with the let-bound name unconstrained, which a record in scope turned
     into a reported counterexample (`next = -1` for `next = c + n`). *)
  | A.ERecord (fs, _) -> fold acc (List.map snd fs)
  | A.ERecordUpdate (r, fs, _) -> fold acc (r :: List.map snd fs)
  | A.EIf (c, t, f, _) -> fold acc [ c; t; f ]
  | A.ERestrict (es, b, _) -> fold acc (es @ [ b ])
  | A.EMock (es, h, b, _) -> fold acc ((es @ [ h ]) @ [ b ])
  | A.ELet (b, _) -> fold (pat_binders b.A.bind_pat @ acc) [ b.A.bind_expr ]
  | A.EMatch (x, brs, _) ->
    List.fold_left
      (fun acc (br : A.branch) ->
        Option.bind acc (fun acc ->
            let acc = pat_binders br.A.branch_pat @ acc in
            let acc = match br.A.branch_guard with Some g -> expr_vars acc g | None -> Some acc in
            Option.bind acc (fun acc -> expr_vars acc br.A.branch_body)))
      (expr_vars acc x) brs
  | _ -> None

(* [e] with [x := rhs], or [None] when that could capture or [e] has a node
   this does not model.  [expr_vars] over-approximates every name a node
   binds or mentions, which is all the capture test needs. *)
let subst_let (x : string) (rhs : A.expr) (e : A.expr) : A.expr option =
  match expr_vars [] rhs, expr_vars [] e with
  | Some rhs_vars, Some _ ->
    let rec go (e : A.expr) : A.expr option =
      let all es = List.fold_right (fun a acc -> match go a, acc with Some a, Some l -> Some (a :: l) | _ -> None) es (Some []) in
      match e with
      | A.EVar { A.txt; _ } -> Some (if txt = x then rhs else e)
      | A.ELit _ -> Some e
      | A.EApp (f, args, sp) -> (match go f, all args with Some f, Some a -> Some (A.EApp (f, a, sp)) | _ -> None)
      | A.ECon (c, es, sp) -> Option.map (fun es -> A.ECon (c, es, sp)) (all es)
      | A.ETuple (es, sp) -> Option.map (fun es -> A.ETuple (es, sp)) (all es)
      | A.EAtom (a, es, sp) -> Option.map (fun es -> A.EAtom (a, es, sp)) (all es)
      | A.EField (r, n, sp) -> Option.map (fun r -> A.EField (r, n, sp)) (go r)
      | A.EAnnot (r, t, sp) -> Option.map (fun r -> A.EAnnot (r, t, sp)) (go r)
      | A.EAssert (claim, sp) -> Option.map (fun p -> A.EAssert (p, sp)) (go claim)
      | A.ERecord (fs, sp) ->
        Option.map (fun vs -> A.ERecord (List.combine (List.map fst fs) vs, sp)) (all (List.map snd fs))
      | A.ERecordUpdate (r, fs, sp) -> (
        match go r, all (List.map snd fs) with
        | Some r, Some vs -> Some (A.ERecordUpdate (r, List.combine (List.map fst fs) vs, sp))
        | _ -> None)
      | A.EIf (c, t, f, sp) -> (
        match go c, go t, go f with Some c, Some t, Some f -> Some (A.EIf (c, t, f, sp)) | _ -> None)
      | A.EBlock (es, sp) -> Option.map (fun es -> A.EBlock (es, sp)) (all es)
      | A.ELet (b, sp) ->
        let bs = pat_binders b.A.bind_pat in
        if List.exists (fun n -> n = x || List.mem n rhs_vars) bs then None
        else Option.map (fun r -> A.ELet ({ b with A.bind_expr = r }, sp)) (go b.A.bind_expr)
      | A.EMatch (s, brs, sp) ->
        let branch (br : A.branch) =
          let bs = pat_binders br.A.branch_pat in
          if List.exists (fun n -> n = x || List.mem n rhs_vars) bs then None
          else
            let g = match br.A.branch_guard with Some g -> Option.map Option.some (go g) | None -> Some None in
            match g, go br.A.branch_body with
            | Some g, Some b -> Some { br with A.branch_guard = g; branch_body = b }
            | _ -> None
        in
        let brs' = List.fold_right (fun br acc -> match branch br, acc with Some b, Some l -> Some (b :: l) | _ -> None) brs (Some []) in
        (match go s, brs' with Some s, Some brs -> Some (A.EMatch (s, brs, sp)) | _ -> None)
      | _ -> None
    in
    go e
  | _ -> None

let rec inline_lets (e : A.expr) : A.expr option =
  match e with
  | A.EBlock (es, _) ->
    let rec block = function
      | [] -> None
      | [ last ] -> inline_lets last
      | A.ELetFn _ :: rest -> block rest
      | A.ELet ({ A.bind_pat = A.PatVar { A.txt = x; _ }; bind_expr = rhs; _ }, _) :: rest -> (
        let rest' =
          List.fold_right
            (fun st acc -> match subst_let x rhs st, acc with Some st, Some l -> Some (st :: l) | _ -> None)
            rest (Some [])
        in
        match rest' with Some rest -> block rest | None -> None)
      | _ -> None
    in
    block es
  | A.EIf (c, t, f, sp) -> (
    match inline_lets t, inline_lets f with Some t, Some f -> Some (A.EIf (c, t, f, sp)) | _ -> None)
  | A.EMatch (s, brs, sp) ->
    let brs' =
      List.fold_right
        (fun (br : A.branch) acc ->
          match inline_lets br.A.branch_body, acc with
          | Some b, Some l -> Some ({ br with A.branch_body = b } :: l)
          | _ -> None)
        brs (Some [])
    in
    Option.map (fun brs -> A.EMatch (s, brs, sp)) brs'
  | _ -> Some e

(* A record-returning body with its simple lets inlined ([inline_lets]), a
   call in statement position (`Actor.reply(to, x)`, `println(…)`) dropped
   first: it binds nothing, and the value the body returns does not depend
   on it. The actor walk can supply a lemma's checked theorem at its call
   site. Use a synthetic assertion to carry that fact through the same
   capture-avoiding substitution as the returned fields. [tails_bound]
   reads these assertions only at sites confirmed by that walk. *)
let record_body ~statement_claims (e : A.expr) : A.expr =
  let rec drop_stmts (e : A.expr) : A.expr =
    match e with
    | A.EBlock (es, sp) ->
      let rec go = function
        | [] -> []
        | [ last ] -> [ drop_stmts last ]
        | st :: rest ->
          (match statement_claims st with
           | Some claims ->
             let span = March_typecheck.Typecheck.span_of_expr st in
             List.map (fun claim -> A.EAssert (claim, span)) claims @ go rest
           | None -> match st with A.EApp _ -> go rest | _ -> st :: go rest)
      in
      A.EBlock (go es, sp)
    | A.EIf (c, t, f, sp) -> A.EIf (c, drop_stmts t, drop_stmts f, sp)
    | A.EMatch (s, brs, sp) ->
      A.EMatch (s, List.map (fun (br : A.branch) -> { br with A.branch_body = drop_stmts br.A.branch_body }) brs, sp)
    | _ -> e
  in
  (* Bounded: [inline_lets] substitutes textually, so a chain of lets that
     each reuse the one before grows exponentially (a stdlib body hung the
     checker).  Each step's block is measured and inlining stops past
     [budget] nodes; the body is then used as written, its let-bound names
     make the tail [opaque_tail], and the cost is a skip, never an error. *)
  let budget = 2000 in
  let rec size (e : A.expr) : int =
    match e with
    | A.EApp (f, args, _) -> List.fold_left (fun n a -> n + size a) (1 + size f) args
    | A.ECon (_, es, _) | A.ETuple (es, _) | A.EAtom (_, es, _) | A.EBlock (es, _) ->
      List.fold_left (fun n a -> n + size a) 1 es
    | A.EField (r, _, _) | A.EAnnot (r, _, _) | A.EAssert (r, _) -> 1 + size r
    | A.ERecord (fs, _) -> List.fold_left (fun n (_, v) -> n + size v) 1 fs
    | A.ERecordUpdate (r, fs, _) -> List.fold_left (fun n (_, v) -> n + size v) (1 + size r) fs
    | A.EIf (c, t, f, _) -> 1 + size c + size t + size f
    | A.ERestrict (es, b, _) -> List.fold_left (fun n x -> n + size x) (1 + size b) es
    | A.EMock (es, h, b, _) -> List.fold_left (fun n x -> n + size x) (1 + size b) (es @ [ h ])
    | A.ELet (b, _) -> 1 + size b.A.bind_expr
    | A.EMatch (x, brs, _) ->
      List.fold_left (fun n (br : A.branch) -> n + size br.A.branch_body) (1 + size x) brs
    | _ -> 1
  in
  let rec bounded (e : A.expr) : A.expr option =
    match e with
    | A.EBlock (es, sp) ->
      let rec block = function
        | [] -> None
        | [ last ] -> bounded last
        | (A.EAssert _ as st) :: rest ->
          Option.map (fun tail -> A.EBlock ([st; tail], sp)) (block rest)
        | A.ELetFn _ :: rest -> block rest
        | A.ELet ({ A.bind_pat = A.PatVar { A.txt = x; _ }; bind_expr = rhs; _ }, _) :: rest -> (
          let rest' =
            List.fold_right
              (fun st acc ->
                match acc with
                | None -> None
                | Some l -> (match subst_let x rhs st with Some st -> Some (st :: l) | None -> None))
              rest (Some [])
          in
          match rest' with
          | Some rest when List.fold_left (fun n st -> n + size st) 0 rest <= budget -> block rest
          | _ -> None)
        | _ -> None
      in
      if List.fold_left (fun n st -> n + size st) 0 es > budget then None else block es
    | A.EIf (c, t, f, sp) -> (
      match bounded t, bounded f with Some t, Some f -> Some (A.EIf (c, t, f, sp)) | _ -> None)
    | A.EMatch (x, brs, sp) ->
      let brs' =
        List.fold_right
          (fun (br : A.branch) acc ->
            match acc, bounded br.A.branch_body with
            | Some l, Some b -> Some ({ br with A.branch_body = b } :: l)
            | _ -> None)
          brs (Some [])
      in
      Option.map (fun brs -> A.EMatch (x, brs, sp)) brs'
    | _ -> Some e
  in
  match bounded (drop_stmts e) with Some b -> b | None -> e

(* The body Tier 2 reads: lets inlined where that is safe, else as written. *)
let induction_body (e : A.expr) : A.expr =
  match inline_lets e with Some b -> b | None -> e

(* Does [check_post_induction] reach a body shape it checks BY INDUCTION
   (Shape 1 or Shape 2), rather than Shape 3's induction-free tail walk?
   Solver-free.  Gates the `elts` path's induction attempt only; what the
   audit asks ("is it checked at all") is [return_refinement_checked]. *)
let post_induction_checks (fd : A.fn_def) : bool =
  match post_induction_shape fd with
  | None -> false
  | Some (_, _, params, _, c, _) -> (
    match induction_body c.A.fc_body with
    | A.ECon _ -> true
    | A.EMatch (A.EVar sv, _, _) when List.mem sv.A.txt params ->
      induction_match_adt c sv.A.txt <> None
    | body -> induction_if_match c params body <> None)

(* Record one Tier 2 postcondition verdict, exactly as [check_post]'s [note]
   does for the direct path: `@[trusted]` accepts a skip, and `cap verified`
   escalates one to an error.  Tier 2 used to record its ledger entry and
   stop there, so an unproved list/ADT contract inside `cap verified`
   compiled in silence (2026-10-24).  Gated on [record], which the caller
   threads from [emit], so the propagation pre-pass neither counts nor
   reports. *)
let record_tier2 ~record errctx (fd : A.fn_def) (pred : A.expr) (v : Obligation.verdict) : unit =
  if record then begin
    let v = match v with Obligation.Skipped _ when !trusted_fn -> Obligation.Trusted | _ -> v in
    Obligation.record
      { Obligation.span = fd.A.fn_name.A.span; callee = fd.A.fn_name.A.txt
      ; predicate = pred_str pred; verdict = v; kind = Obligation.Postcondition; inst = None };
    match v with
    | Obligation.Skipped r when !strict_verified ->
      Err.error ~code:Err.Code.refinement_unverified errctx ~span:fd.A.fn_name.A.span
        (Printf.sprintf
           "`cap verified` module: cannot verify return type constraint `%s` on `%s` (%s: %s)\n%s"
           (pred_str pred) fd.A.fn_name.A.txt (Obligation.reason_name r)
           (Obligation.reason_detail r)
           "note: strengthen the return expression so the checker can see it satisfies this \
            contract, rewrite the predicate into the fragment the checker supports, or remove \
            `cap verified` from this module — it asks for every obligation to be discharged")
    | _ -> ()
  end

(* Why [post_induction_shape] declined a REFINED return, as a recorded skip
   reason: a return refinement no path checks must still file an obligation
   (2026-10-24), or `--refine-report` cannot tell it from no contract. *)
let tier2_declined_reason (fd : A.fn_def) (pred : A.expr) : Obligation.reason =
  let self = fd.A.fn_name.A.txt in
  match fd.A.fn_clauses with
  | [] | _ :: _ :: _ ->
    Obligation.Unreflectable_subject
      (Printf.sprintf
         "the return expression of `%s` (a definition of %d clauses; the induction path models one)"
         self (List.length fd.A.fn_clauses))
  | [ c ] when c.A.fc_guard <> None ->
    Obligation.Unreflectable_subject
      (Printf.sprintf "the return expression of `%s` (a guarded clause; the induction path models none)" self)
  | [ c ] -> (
    let binder = match fd.A.fn_ret_ty with Some (A.TyRefine (_, b, _)) -> binder_name b | _ -> "_" in
    match classify_pred binder (List.map param_name_of c.A.fc_params) pred with
    | Unusable -> Obligation.Unreflectable_predicate (pred_str pred, None)
    | Closed | Relational _ ->
      Obligation.Unreflectable_subject
        (Printf.sprintf
           "the return expression of `%s` (its return type has no measure or datatype the checker declares)"
           self))

let check_post_induction ~root (errctx : Err.ctx) ?(record = true) (fd : A.fn_def) : bool =
  let self = fd.A.fn_name.A.txt in
  let dummy_span = fd.A.fn_name.A.span in
  let evar x = A.EVar { A.txt = x; A.span = dummy_span } in
  match post_induction_shape fd with
  | None ->
    (match Option.map unlinear fd.A.fn_ret_ty with
     | Some (A.TyRefine (_, _, pred)) ->
       record_tier2 ~record errctx fd pred (Obligation.Skipped (tier2_declined_reason fd pred))
     | _ -> ());
    false
  | Some (ret_adt, binder, params, pred, c, ps) ->
      (* The positive-goal models of every tail [check_tail] REFUTED, as
         candidate counterexamples for [settle_refutation]. *)
      let refuted_models : (string * string) list list ref = ref [] in
      (* ── A refutation is a CANDIDATE, not a verdict ─────────────────────
         [check_tail] calls a tail violated when the negated goal is valid
         under the facts it built.  That is exactly as sound as the encoding
         of those facts, and an encoding slip turns a TRUE contract into a
         "violation": `copy2`'s inner `Cons(h2, t)` once rebound the `t` the
         outer pattern equation was about, which made `len(_) == len(xs)`
         read as `2 + len(t) == 1 + len(t)`.  The ledger then counted a
         violation that no diagnostic ever reported.

         So a refuted obligation counts as [Violated] only once the
         interpreter REPRODUCES it (a decoded model of a refuted tail, or the
         small-value battery, run through the function and observed to return
         a value outside the predicate), and then it is reported, exactly as
         [check_post] reports a witness-confirmed failure.  Anything else is a
         [Refuted_unconfirmed] skip: the ledger and the diagnostics agree
         either way.  Recording pass only ([record]), like the ledger. *)
      let settle_refutation () : Obligation.verdict =
        let fn_params = List.map (fun fp -> (param_name_of fp, param_ty_of fp)) c.A.fc_params in
        let witness =
          match
            List.find_map
              (fun model -> Witness.confirm_post ~fn_name:self ~fn_params ~binder ~ret_pred:pred ~model)
              (List.rev !refuted_models)
          with
          | Some w -> Some w
          | None -> Witness.confirm_enumerative ~fn_name:self ~fn_params ~binder ~ret_pred:pred
        in
        match witness with
        | None -> Obligation.Skipped Obligation.Refuted_unconfirmed
        | Some (args, ret) ->
          let p = pred_str pred in
          let but =
            match Witness.render_call self args, Witness.render_value ret with
            | Some call, Some ret_str -> Printf.sprintf "\n\nbut %s returns %s." call ret_str
            | _ -> ""
          in
          let message, notes = post_violation ~fn_name:(Some self) ~pred:p but in
          Err.report errctx
            { March_errors.Errors.severity = March_errors.Errors.Error
            ; span = c.A.fc_span
            ; message
            ; labels = []
            ; notes
            ; code = March_errors.Errors.Code.return_refinement_violated; fix = None };
          Obligation.Violated
      in
      (* ── The single VC builder, shared by every accepted body shape ────────
         [mctx] is the INDUCTION context — the matched parameter, its ADT sort,
         its index in the parameter list, and the structurally-smaller variables
         computed over the whole clause body.  It is the only thing that
         licenses an induction hypothesis, so a body with no top-level match
         passes [None] and can therefore never assume one.  [pat] is the pattern
         equation for the arm under check (its constructor and flat binders); it
         is meaningful only alongside an [mctx], since the equation's left-hand
         side IS the matched parameter.

         There is deliberately ONE generator: a second, parallel VC builder for
         the non-match shape could drift from this one, the hazard recorded at
         [postcond_infer.ml:25]. *)
      let check_tail
          ~(mctx : (string * string * int * (string, unit) Hashtbl.t) option)
          ~(pat : ((string * Smt.sort) list * (string * string * string * string list) list) option)
          ~(refute : bool)
          ((path, tail_e) : (A.expr * bool) list * A.expr) : Obligation.verdict option =
            if diverging_tail tail_e then Some Obligation.Proved else
            (* ── Per-VC state ───────────────────────────────────────────────
               [declare] is the well-sortedness guard: one symbol at two sorts
               makes z3 emit an `(error …)`, which desynchronises the shared
               `z3 -in` channel and silently disables refinement checking for the
               rest of the compilation.  Any conflict abandons the whole VC. *)
            let decls : (string, Smt.sort) Hashtbl.t = Hashtbl.create 16 in
            let conflict = ref false in
            (* The opaque `Elem` is "not known yet" (see [resolve_sorts]), so it
               agrees with any sort and gives way to a concrete one: a list
               pattern's `h` is `Elem` until a guard `h > 0` reads it as Int. *)
            let rec meet (a : Smt.sort) (b : Smt.sort) : Smt.sort option =
              match a, b with
              | Smt.SData ("Elem", []), x | x, Smt.SData ("Elem", []) -> Some x
              | Smt.SData (n, xs), Smt.SData (m, ys) when n = m && List.length xs = List.length ys ->
                let zs = List.map2 meet xs ys in
                if List.for_all Option.is_some zs then Some (Smt.SData (n, List.map Option.get zs)) else None
              | Smt.SSet x, Smt.SSet y -> Option.map (fun z -> Smt.SSet z) (meet x y)
              | x, y -> if x = y then Some x else None
            in
            let declare n s =
              match Hashtbl.find_opt decls n with
              | None -> Hashtbl.replace decls n s; true
              | Some s' -> (
                match meet s' s with
                | Some m -> Hashtbl.replace decls n m; true
                | None -> conflict := true; false)
            in
            let assume = ref [] in
            let ctr = ref 0 in
            let fresh s =
              incr ctr;
              let n = Printf.sprintf "$t2f%d" !ctr in
              Hashtbl.replace decls n s;
              Smt.Const n
            in
            let ok = ref true in
            (match mctx with
             | Some (mparam, madt, _, _) ->
               if not (declare mparam (adt_sort madt)) then ok := false
             | None -> ());
            (match pat with
             | Some (binder_sorts, _) ->
               List.iter
                 (fun (n, s) -> if not (declare n s) then ok := false)
                 binder_sorts
             | None -> ());
            List.iter
              (fun fp ->
                match param_ty_of fp with
                (* A type-variable parameter is an opaque element. *)
                | Some (A.TyVar _) -> if not (declare (param_name_of fp) (Smt.sdata "Elem")) then ok := false
                | t -> (
                  match Option.bind t smt_sort_of_ty with
                  | Some s -> if not (declare (param_name_of fp) s) then ok := false
                  | None -> ()))
              c.A.fc_params;
            (* Hypotheses loaded after the reflectors are defined (below). *)
            let param_refinements =
              List.filter_map
                (fun fp ->
                  match param_ty_of fp with
                  | Some (A.TyRefine (base, bnd, p)) ->
                    let adt =
                      match smt_sort_of_ty base with Some (Smt.SData (n, _)) -> n | _ -> ""
                    in
                    Some (param_name_of fp, binder_name bnd, adt, p)
                  | _ -> None)
                c.A.fc_params
            in
            (* ── Reflection, always at a KNOWN expected sort ─────────────── *)
            let rec reflect_at (s : Smt.sort) (e : A.expr) : Smt.term option =
              match s with
              | Smt.SData (d, _) when d <> "Elem" -> reflect_dt d e
              (* An Int payload the reflection cannot place (an `if` computing
                 a height) is an unconstrained Int: weaker, never wrong. *)
              | Smt.SInt -> (match reflect_int e with Some t -> Some t | None -> Some (fresh s))
              (* An `Elem` payload that is a variable stays that variable, so
                 `Cons(h, acc)` keeps `h` for a structural `elts`; its sort
                 is whatever the variable already has, or `Elem`, and
                 [resolve_sorts] settles the instance. *)
              | Smt.SData ("Elem", []) -> (
                match e with
                | A.EVar { A.txt = x; _ } -> if declare x s then Some (Smt.Const x) else None
                (* A call whose contract measures its result with an
                   axiomatised datatype measure (`ne(_) == ...`) returns that
                   datatype: reflect it there, so the element carries the
                   callee's contract (or, inside a certified SCC, its
                   hypothesis), as the same call does in a datatype field.
                   `Cons(node_insert(c, ..), rest)` used to drop it into a
                   fresh opaque element. *)
                | A.EApp (A.EVar { A.txt = f; _ }, args, csp) -> (
                  let measured_adt (b : string) (q : A.expr) : string option =
                    let found = ref None in
                    iter_all
                      (fun x ->
                        match x with
                        | A.EApp (A.EVar { A.txt = m; _ }, [ A.EVar { A.txt = v; _ } ], _)
                          when !found = None && (v = b || v = "_") ->
                          found := Hashtbl.find_opt axiom_measures m
                        | _ -> ())
                      q;
                    !found
                  in
                  let usable d' = tier2_adt d' && d' <> list_adt in
                  match call_post csp f args with
                  | Some (_, _, Some d') when usable d' -> reflect_dt d' e
                  | Some (b, q, _) -> (
                    match measured_adt b q with
                    | Some d' when usable d' -> reflect_dt d' e
                    | _ -> Some (fresh s))
                  | None -> Some (fresh s))
                | _ -> Some (fresh s))
              (* A Bool field, or any other payload, is invisible to a
                 structural measure: an unconstrained constant of the right
                 sort keeps the VC well-sorted and asserts nothing. *)
              | _ -> Some (fresh s)
            and reflect_dt (d : string) (e : A.expr) : Smt.term option =
              match e with
              | A.EVar { A.txt = x; _ } ->
                if declare x (adt_sort d) then Some (Smt.Const x) else None
              | A.ECon (ct, args, sp) when ctor_belongs ct.A.txt d ->
                let k = ctor_k ct.A.txt d in
                let fs = try Hashtbl.find ctor_field_sorts k with Not_found -> [] in
                if List.length fs <> List.length args then None
                else
                  List.fold_right2
                    (fun a s acc ->
                      match reflect_at s a, acc with
                      | Some t, Some ts -> Some (t :: ts)
                      | _ -> None)
                    args fs (Some [])
                  |> Option.map (fun ts ->
                       match March_ast.Bounded_pred.contains pred, caller_sort_at sp with
                       | true, Some (Smt.SData (a, _) as sort) when a = d -> Smt.Ctor (k, sort, ts)
                       | _ -> ctor_term d k ts)
              (* ── THE INDUCTION HYPOTHESIS ─────────────────────────────────
                 A self-recursive call returning this datatype.  It becomes a
                 fresh opaque constant; the postcondition is assumed ABOUT that
                 constant if and only if the argument at the MATCHED parameter's
                 position is a variable in [structural_subvars].  Any other
                 recursive call still reflects (so the arm can be attempted) but
                 carries NO assumption — an unconstrained constant proves
                 nothing, which is exactly the skip we want.  With no [mctx]
                 there is no matched parameter and hence nothing that could be
                 structurally smaller, so no IH is ever available. *)
              | A.EApp (A.EVar { A.txt = f; _ }, args, csp) when f = self && d = ret_adt ->
                incr ctr;
                let nm = Printf.sprintf "$t2rec%d" !ctr in
                Hashtbl.replace decls nm (adt_sort ret_adt);
                let cst = Smt.Const nm in
                let ih_arg =
                  match mctx with
                  | Some (_, _, mparam_idx, sset)
                    when (match List.nth_opt args mparam_idx with
                          | Some (A.EVar v) -> Hashtbl.mem sset v.A.txt
                          | _ -> false) ->
                    Some ()
                  (* Termination phase 3 (§4.2): an eligible SELF-edge span of
                     a certified SCC ([ih_spans]: rule (a) held there) carries
                     the hypothesis with no structural argument and no
                     matched parameter. *)
                  | _ when ih_self_edge csp ~callee:fd.A.fn_name.A.span -> Some ()
                  | _ -> None
                in
                (match ih_arg with
                 | Some _ ->
                   (* A non-variable actual (`Cons(h, acc)` in an accumulator
                      call) is bound to a fresh constant reflected at its
                      parameter's sort, so the hypothesis reads a measure of a
                      NAME: the predicate translator would otherwise re-reflect
                      the constructor with its own resolvers, declaring `h`
                      at a sort that disagrees with its pattern binder. *)
                   let param_sort i =
                     match List.nth_opt c.A.fc_params i with
                     | Some fp -> Option.bind (param_ty_of fp) smt_sort_of_ty
                     | None -> None
                   in
                   let env =
                     List.mapi (fun i n -> (i, n, List.nth_opt args i)) params
                     |> List.filter_map (function
                          | _, "_", _ | _, _, None -> None
                          | _, n, Some (A.EVar _ as a) -> Some (n, a)
                          | i, n, Some a -> (
                            match param_sort i with
                            | Some srt -> (
                              match reflect_at srt a with
                              | Some t ->
                                incr ctr;
                                let nm = Printf.sprintf "$t2arg%d" !ctr in
                                Hashtbl.replace decls nm srt;
                                assume := Smt.Eq (Smt.Const nm, t) :: !assume;
                                Some (n, evar nm)
                              | None -> None)
                            | None -> Some (n, a)))
                   in
                   if List.for_all (fun p -> List.mem_assoc p env) ps then
                     (match pred_term cst (subst_params env pred) with
                      | Some t -> assume := t :: !assume
                      | None -> ())
                 | None -> ());
                Some cst
              (* Another function's call at a datatype sort Tier 2 declares: a
                 constant carrying that function's PROVED contract (plan steps
                 2.5 and 4.2), conjunct by conjunct, so `Nil -> reverse(acc)`
                 reads `reverse`'s postcondition and `make_node(l, k, r)` reads
                 `make_node`'s. *)
              (* [call_post], not [post_lookup]: a call to ANOTHER member of a
                 certified mutual SCC reads that member's hypothesis at an
                 eligible span ([ih_at]), as a self-call does above; outside
                 the IH rounds [ih_at] answers nothing and this is the plain
                 proved-contract lookup it was. *)
              | A.EApp (A.EVar { A.txt = f; _ }, args, csp) when tier2_adt d -> (
                match call_post csp f args with
                | None -> None
                | Some (b, q, _) ->
                  incr ctr;
                  let nm = Printf.sprintf "$t2call%d" !ctr in
                  Hashtbl.replace decls nm (adt_sort d);
                  let cst = Smt.Const nm in
                  let first = List.map (pred_term_as ~bnd:b ~adt:d cst) (pred_conjuncts q) in
                  (* A conjunct over a CONSTRUCTOR argument fails as a whole
                     when one of its fields does not translate (an inlined
                     `let bm = bitmap_set(..)`, a call with no contract).
                     Retry with each constructor argument bound to a fresh
                     name reflected through [reflect_dt], whose [reflect_at]
                     makes such an Int field an unconstrained constant, as
                     it does for a tail: weaker, never wrong (todo
                     2026-11-08-refine-let-opaque-int-in-ctor-argument). *)
                  let conjs =
                    if List.for_all Option.is_some first then first
                    else
                      let named =
                        List.map
                          (fun a ->
                            match a with
                            | A.ECon (ct, _, _) -> (
                              match sort_of_ctor ct.A.txt with
                              | Some d' when tier2_adt d' -> (
                                match reflect_dt d' a with
                                | Some t ->
                                  incr ctr;
                                  let an = Printf.sprintf "$t2carg%d" !ctr in
                                  Hashtbl.replace decls an (adt_sort d');
                                  assume := Smt.Eq (Smt.Const an, t) :: !assume;
                                  evar an
                                | None -> a)
                              | _ -> a)
                            | _ -> a)
                          args
                      in
                      if named = args then first
                      else
                        match call_post csp f named with
                        | Some (b', q', _) when List.length (pred_conjuncts q') = List.length first ->
                          List.map2
                            (fun t1 conj -> match t1 with Some _ -> t1 | None -> pred_term_as ~bnd:b' ~adt:d cst conj)
                            first (pred_conjuncts q')
                        | _ -> first
                  in
                  List.iter (function Some t -> assume := t :: !assume | None -> ()) conjs;
                  Some cst)
              | _ -> None
            and reflect_int (e : A.expr) : Smt.term option =
              (* Program text (a tail or a guard): no set vocabulary. *)
              smt_of ~vocab:false ~resolve_var:rv_int ~resolve_measure:rm ~resolve_measure_app:rma e
            (* A name already declared (a type-variable parameter at `Elem`)
               keeps its sort; [resolve_sorts] settles it from its uses.  Only
               a name nothing declared is taken to be an Int. *)
            and rv_int (x : string) : Smt.term option =
              if Hashtbl.mem decls x then Some (Smt.Const x)
              else if declare x Smt.SInt then Some (Smt.Const x)
              else None
            and rm (m : string) (x : string) : Smt.term option =
              let abs_of_name () =
                match Hashtbl.find_opt decls x with
                | Some (Smt.SData (d, _)) -> Option.map (fun am -> (am, d)) (abstraction_measure m d)
                | _ -> None
              in
              match abs_of_name () with
              | Some (am, d) -> Option.map (fun t -> Smt.App (am, [ t ])) (reflect_dt d (evar x))
              | None ->
              match list_structure_measure m with
              | Some lm -> Option.map (fun t -> Smt.App (lm, [ t ])) (reflect_dt list_adt (evar x))
              | None ->
              if not (is_axiom_measure m) then None
              else
                let a = Hashtbl.find axiom_measures m in
                Option.map (fun t -> Smt.App (m, [ t ])) (reflect_dt a (evar x))
            and rma (m : string) (arg : Smt.term) : Smt.term option =
              let arg_adt =
                match arg with
                | Smt.Const n -> (match Hashtbl.find_opt decls n with Some (Smt.SData (d, _)) -> Some d | _ -> None)
                | Smt.Ctor (_, Smt.SData (d, _), _) -> Some d
                | _ -> None
              in
              match Option.bind arg_adt (abstraction_measure m) with
              | Some am -> Some (Smt.App (am, [ arg ]))
              | None ->
              match list_structure_measure m with
              | Some lm -> Some (Smt.App (lm, [ arg ]))
              | None ->
              if not (is_axiom_measure m) then None
              else
                match concrete_measure_app m arg with
                | Some n -> Some (Smt.IntLit n)
                | None -> Some (Smt.App (m, [ arg ]))
            (* Reflect the return PREDICATE with its binder standing for [bt].
               The binder is ADT-valued, so it can appear only under a measure
               (`size(_)`) or as a bare occurrence; both route to [bt]. *)
            and pred_term (bt : Smt.term) (p : A.expr) : Smt.term option =
              pred_term_as ~bnd:binder ~adt:ret_adt bt p
            (* A predicate whose binder [bnd] stands for [bt], a term of datatype
               [adt]: this function's own return, or a callee's. *)
            and pred_term_as ~(bnd : string) ~(adt : string) (bt : Smt.term) (p : A.expr) :
                Smt.term option =
              let rv x = if x = bnd || x = "_" then Some bt else rv_int x in
              let rm' m x =
                match list_structure_measure m with
                | _ when (x = bnd || x = "_") && abstraction_measure m adt <> None ->
                  Option.map (fun am -> Smt.App (am, [ bt ])) (abstraction_measure m adt)
                | Some lm when (x = bnd || x = "_") && adt = list_adt -> Some (Smt.App (lm, [ bt ]))
                | Some _ -> rm m x
                | None ->
                if not (is_axiom_measure m) then None
                else if x = bnd || x = "_" then Some (Smt.App (m, [ bt ]))
                else rm m x
              in
              (* A measure over a CALL (`tree_elts(make_node(lr, k, r))` in a
                 substituted callee contract) reflects the call through
                 [reflect_dt], which carries that callee's own contract. *)
              let rmc m f cargs =
                let adt =
                  match list_structure_measure m with
                  | Some _ -> Some list_adt
                  | None -> if is_axiom_measure m then Hashtbl.find_opt axiom_measures m else None
                in
                match adt with
                | Some a ->
                  Option.bind
                    (reflect_dt a (A.EApp (A.EVar { A.txt = f; A.span = dummy_span }, cargs, dummy_span)))
                    (fun t -> rma m t)
                | None -> None
              in
              smt_of ~resolve_var:rv ~resolve_measure:rm' ~resolve_measure_app:rma
                ~resolve_measure_call:rmc p
            in
            (* The pattern equation.  Without it a match arm knows nothing about
               the scrutinee, and even the BASE case (`size(t) + 1` with `t =
               Leaf`) is unprovable.  A body with no match has no scrutinee to
               constrain — the parameters stay universally quantified, which is
               strictly WEAKER than any equation, so omitting it cannot make a
               goal provable that would otherwise fail. *)
            (match pat, mctx with
             | None, _ -> ()
             (* One equation per constructor pattern, nested ones included
                (plan step 4.3): `var = Ctor(names)`, the first over the
                matched parameter, each nested one over its fresh name. *)
             | Some (_, equations), Some _ ->
               List.iter
                 (fun (var, adt, ctor, names) ->
                   assume :=
                     Smt.Eq (Smt.Const var, ctor_term adt ctor (List.map (fun n -> Smt.Const n) names))
                     :: !assume)
                 equations
             (* A pattern with no matched parameter is not a shape we build. *)
             | Some _, None -> ok := false);
            (* A parameter's refinement is a hypothesis: every call site is
               obliged to establish it (a local that escapes reaches here with
               its parameter refinements stripped, see
               [Refine_check.visit_local_fn]).  A conjunct that does not
               translate is dropped, which only loses a proof. *)
            List.iter
              (fun (name, bnd, adt, p) ->
                List.iter
                  (fun conj ->
                    match pred_term_as ~bnd ~adt (Smt.Const name) conj with
                    | Some t -> assume := t :: !assume
                    | None -> ())
                  (pred_conjuncts p))
              param_refinements;
            (* Reflecting the tail is what mints the IH assumptions, so it must
               happen before the assumption list is read. *)
            let tail_term = reflect_dt ret_adt tail_e in
            (* A scalar call in a guard (`compare_by(cmp, x, k) < 0`, plan step
               4.4) becomes a constant carrying its callee's PROVED contract,
               so `c == 0` in the equal branch gives `x == k`.  A call with no
               scalar contract is left alone, and the guard then does not
               translate, as before. *)
            (* One constant per callee and variable arguments: `let c =
               compare_by(cmp, x, k)` is inlined into every guard that reads
               `c`, and those copies are one value.  Only all-variable
               arguments are identified, the shape an inlined `let` leaves. *)
            let call_consts : (string, string) Hashtbl.t = Hashtbl.create 4 in
            let rec abstract_calls (e : A.expr) : A.expr =
              match e with
              | A.EApp ((A.EVar { A.txt = f; _ } as hd), args, sp)
                when not (List.mem f predicate_operators) && not (is_measure_app f) -> (
                let args = List.map abstract_calls args in
                let key =
                  if List.for_all (function A.EVar _ -> true | _ -> false) args then
                    Some (f ^ "(" ^ String.concat "," (List.map (function A.EVar { A.txt; _ } -> txt | _ -> "") args) ^ ")")
                  else None
                in
                match Option.bind key (Hashtbl.find_opt call_consts) with
                | Some nm -> A.EVar { A.txt = nm; A.span = sp }
                | None ->
                match !post_lookup f args with
                | Some (b, q, marker) when scalar_sort_of_marker marker <> None ->
                  let srt = Option.get (scalar_sort_of_marker marker) in
                  incr ctr;
                  let nm = Printf.sprintf "$t2s%d" !ctr in
                  Option.iter (fun k -> Hashtbl.replace call_consts k nm) key;
                  Hashtbl.replace decls nm srt;
                  let rv x = if x = b || x = "_" then Some (Smt.Const nm) else rv_int x in
                  List.iter
                    (fun conj ->
                      match smt_of ~resolve_var:rv ~resolve_measure:rm ~resolve_measure_app:rma conj with
                      | Some t -> assume := t :: !assume
                      | None -> ())
                    (pred_conjuncts q);
                  A.EVar { A.txt = nm; A.span = sp }
                | _ -> A.EApp (hd, args, sp))
              | A.EApp (f, args, sp) -> A.EApp (abstract_calls f, List.map abstract_calls args, sp)
              | A.EAnnot (x, t, sp) -> A.EAnnot (abstract_calls x, t, sp)
              | _ -> e
            in
            List.iter
              (fun (cond, negated) ->
                let reflected =
                  (* The arm's length fact is for the scalar return check;
                     here the pattern equation and the measure's own axioms
                     already say it. *)
                  if is_len_pattern_fact cond then None
                  else if is_pattern_fact cond then
                    (* A list-pattern fact is a predicate ([list_pattern_fact]). *)
                    smt_of ~resolve_var:rv_int ~resolve_measure:rm ~resolve_measure_app:rma cond
                  else reflect_int (abstract_calls cond)
                in
                match reflected with
                | Some t -> assume := (if negated then Smt.Not t else t) :: !assume
                | None -> ())
              path;
            match tail_term with
            | None -> None
            | Some tt -> (
              match pred_term tt pred with
              | None -> None
              | Some goal ->
                if (not !ok) || !conflict then None
                else
                  let decls =
                    Hashtbl.fold (fun n s acc -> (n, s) :: acc) decls []
                    |> List.sort compare
                  in
                  (* The same sort resolution every other query gets: a
                     parameter declared at a generic instance meets measures
                     declared at their own instances here. *)
                  match resolve_sorts decls goal !assume with
                  | None -> Some (Obligation.Skipped Obligation.Sort_conflict)
                  | Some (decls, goal, assumptions, measure_instances) ->
                  let assumptions = card_facts decls goal assumptions in
                  let vc = { Smt.decls; assumptions; goal } in
                  let preamble =
                    !measure_preamble ^ "\n"
                    ^ query_instance_preamble ~declared:!measure_preamble ~measures:true decls goal
                        assumptions measure_instances
                  in
                  (* Set literals (`elts(Cons(h, Nil))` folds to one) need their
                     `define-sort`s, after everything that declares `Elem`. *)
                  let preamble =
                    let contains hay needle =
                      let n = String.length needle and h = String.length hay in
                      let rec at i = i + n <= h && (String.sub hay i n = needle || at (i + 1)) in
                      at 0
                    in
                    preamble
                    ^ set_preamble ~elem_declared:(contains preamble "(declare-sort Elem 0)")
                        ~str_declared:false ~measure_attached:(!measure_preamble <> "") vc
                  in
                  match Refine.discharge ~root ~preamble vc with
                  | Refine.Verified -> Some Obligation.Proved
                  | _ when not refute -> Some (Obligation.Skipped Obligation.Solver_undecided)
                  (* DEFINITE failure only: "not proved" is not "violated".  The
                     predicate is reported as violated only when its NEGATION is
                     itself Verified — i.e. it can never hold. *)
                  | first ->
                    if Refine.discharge ~root ~preamble { vc with Smt.goal = Smt.Not goal }
                       = Refine.Verified
                    then begin
                      (* A CANDIDATE only: [settle_refutation] decides. *)
                      refuted_models := model_of first :: !refuted_models;
                      Some Obligation.Violated
                    end
                    else Some (Obligation.Skipped Obligation.Solver_undecided))
      in
      (* ── Shape 3: any other body, tail by tail, with NO induction ─────────
         A bare parameter, a `let`, an `if`, a call, a match on something
         that is not a declared-ADT parameter: each return position is
         checked by [check_tail] with no [mctx], so no induction hypothesis
         can ever be assumed (a self-call is an unconstrained constant) and
         no pattern equation is asserted (an inner match's binders are free
         constants: weaker, never wrong).  Before 2026-10-24 every such body
         fell through to `false` and filed NOTHING, so `fn f(xs) : {List(Int)
         | len(_) == len(xs) + 5} do xs end` passed in silence.  A tail under
         an inner binder that reuses a parameter's name is renamed apart
         ([inner_name]), as [check_fn_post_verdict] does; one the renaming
         cannot complete is a recorded skip.  ONE obligation per function,
         like Shape 2: proved iff every tail is. *)
      let shape3 (body : A.expr) : bool =
        let verdicts =
          List.map
            (fun (path, t, bound) ->
              let clash = List.sort_uniq compare (List.filter (fun n -> List.mem n params) bound) in
              let env = List.map (fun n -> (n, inner_name n)) clash in
              match rename_free_checked env t with
              | _, false ->
                Obligation.Skipped
                  (Obligation.Unreflectable_subject
                     (Printf.sprintf
                        "the return expression of `%s` under an inner binding that rebinds `%s`" self
                        (String.concat "`, `" clash)))
              | t', true -> (
                match check_tail ~mctx:None ~pat:None ~refute:record (rename_path clash path, t') with
                | Some v -> v
                | None ->
                  let rendered = pred_str t in
                  Obligation.Skipped
                    (Obligation.Unreflectable_subject
                       (if rendered <> "<predicate>" then
                          Printf.sprintf "the return expression `%s`" rendered
                        else Printf.sprintf "the return expression of `%s`" self))))
            (tails_bound [] [] body)
        in
        let ok = verdicts <> [] && List.for_all (fun v -> v = Obligation.Proved) verdicts in
        let v =
          if ok then Obligation.Proved
          else if not record then Obligation.Skipped Obligation.Solver_undecided
          else if List.mem Obligation.Violated verdicts then settle_refutation ()
          else
            match List.find_opt (fun v -> v <> Obligation.Proved) verdicts with
            | Some v -> v
            | None ->
              Obligation.Skipped
                (Obligation.Unreflectable_subject (Printf.sprintf "the return expression of `%s`" self))
        in
        record_tier2 ~record errctx fd pred v;
        ok
      in
      (* ── Shape 2's engine ───────────────────────────────────────────────────
         [leaves]: the clause body as the leaves of its leading `if` tree
         ([if_leaves]), each with the conditions that reach it.  A leaf that
         matches on [mparam] is checked arm by arm with its pattern equation;
         any other leaf is checked as a catch-all arm.  ONE obligation. *)
      let shape2 (mparam : string) (madt : string) (leaves : ((A.expr * bool) list * A.expr) list) : bool =
        let mparam_idx =
          let rec ix i = function
            | [] -> -1
            | x :: r -> if x = mparam then i else ix (i + 1) r
          in
          ix 0 params
        in
        (* Structurally smaller variables, computed over the WHOLE clause
           body so a nested match contributes its components too. *)
        let sset = structural_subvars ~params mparam (induction_body c.A.fc_body) in
        let mctx = Some (mparam, madt, mparam_idx, sset) in
        (* Every tail's verdict, for the ledger (plan step 2.4).  A tail or
           branch no query could be built for is an unreflectable subject,
           as in Shape 1. *)
        let verdicts : Obligation.verdict list ref = ref [] in
        let unbuilt () =
          Obligation.Skipped
            (Obligation.Unreflectable_subject (Printf.sprintf "the return expression of `%s`" self))
        in
        let proved_tail ~mctx ~pat t =
          let v =
            match check_tail ~mctx ~pat ~refute:record t with Some v -> v | None -> unbuilt ()
          in
          verdicts := v :: !verdicts;
          v = Obligation.Proved
        in
        let reject () = verdicts := unbuilt () :: !verdicts; false in
        (* A constructor pattern as the binders it introduces and one
           equation per constructor in it, nested ones under fresh names
           (plan step 4.3).  [None] for a sub-pattern this does not model
           (a literal, a tuple). *)
        let pat_ctr = ref 0 in
        let rec flatten (var : string) (adt : string) (ctor : string) (subpats : A.pattern list)
            : ((string * Smt.sort) list * (string * string * string * string list) list) option =
          let fsorts = try Hashtbl.find ctor_field_sorts ctor with Not_found -> [] in
          if List.length subpats <> List.length fsorts then None
          else
            let parts =
              List.map2
                (fun p fs ->
                  match p with
                  | A.PatVar n -> Some (n.A.txt, [ (n.A.txt, fs) ], [])
                  | A.PatWild _ ->
                    incr pat_ctr;
                    let n = Printf.sprintf "$w%s%d" ctor !pat_ctr in
                    Some (n, [ (n, fs) ], [])
                  | A.PatCon (ct, sub) -> (
                    match fs with
                    | Smt.SData (sub_adt, _) when ctor_belongs ct.A.txt sub_adt -> (
                      incr pat_ctr;
                      let n = Printf.sprintf "$p%d" !pat_ctr in
                      match flatten n sub_adt (ctor_k ct.A.txt sub_adt) sub with
                      | Some (bs, eqs) -> Some (n, (n, fs) :: bs, eqs)
                      | None -> None)
                    | _ -> None)
                  | _ -> None)
                subpats fsorts
            in
            if List.exists Option.is_none parts then None
            else
              let parts = List.map Option.get parts in
              let names = List.map (fun (n, _, _) -> n) parts in
              Some
                ( List.concat_map (fun (_, bs, _) -> bs) parts,
                  (var, adt, ctor, names) :: List.concat_map (fun (_, _, eqs) -> eqs) parts )
        in
        let check_branch (lpath : (A.expr * bool) list) (br : A.branch) : bool =
          let base_path =
            match br.A.branch_guard with Some g -> (g, false) :: lpath | None -> lpath
          in
          (* Fold, not for_all: no short-circuit, so the VC cache is warmed
             uniformly and the verdict is order-independent. *)
          (* A tail under an inner binder that REBINDS a name this VC
             already gives a meaning to (a parameter, or a binder of the
             arm's own pattern, which the pattern EQUATION is about) is
             not checked: its `t` is not the equation's `t`, and reading
             it as one both refuted the true `copy2` contract and proved a
             false one.  A skip, never a proof or a violation. *)
          let check_tails ~pat body =
            let outer =
              params @ (match pat with Some (bs, _) -> List.map fst bs | None -> [])
            in
            let ts = tails_bound base_path [] body in
            (ts <> [] || reject ())
            && List.fold_left
                 (fun acc (path, t, bound) ->
                   (match
                      List.find_opt (fun n -> List.mem n outer && expr_mentions [ n ] t) bound
                    with
                    | Some n ->
                      verdicts :=
                        Obligation.Skipped
                          (Obligation.Unreflectable_subject
                             (Printf.sprintf
                                "the return expression of `%s` under an inner binding that \
                                 rebinds `%s`"
                                self n))
                        :: !verdicts;
                      false
                    | None ->
                      (* The tail mentions none of [outer]'s rebound
                         names; its path may, about the inner binding. *)
                      proved_tail ~mctx ~pat
                        (rename_path (List.filter (fun n -> List.mem n outer) bound) path, t))
                   && acc)
                 true ts
          in
          match br.A.branch_pat with
          | A.PatCon (ct, subpats) when ctor_belongs ct.A.txt madt -> (
            match flatten mparam madt (ctor_k ct.A.txt madt) subpats with
            | None -> reject ()
            | Some (binder_sorts, equations) ->
              (* A binder that reuses a parameter's name would be
                 conflated with it (both reflect to `Const name`). *)
              if List.exists (fun (n, _) -> List.mem n params) binder_sorts then reject ()
              else check_tails ~pat:(Some (binder_sorts, equations)) br.A.branch_body)
          (* A catch-all arm pins nothing about the scrutinee, so it is
             checked with no pattern equation, which is weaker: whatever
             it proves holds for every value that reaches it (plan step
             4.3).  A variable pattern names the matched parameter. *)
          | A.PatWild _ -> check_tails ~pat:None br.A.branch_body
          | A.PatVar v -> (
            match subst_let v.A.txt (A.EVar { A.txt = mparam; A.span = v.A.span }) br.A.branch_body with
            | Some body -> check_tails ~pat:None body
            | None -> reject ())
          | _ -> reject ()
        in
        (* A leaf that is not the match (the `if` branch that returns
           without looking at the parameter) is checked as a catch-all arm
           is: under its `if` conditions, with no pattern equation. *)
        let check_leaf (lpath, leaf) =
          match leaf with
          | A.EMatch (A.EVar sv, branches, _) when sv.A.txt = mparam ->
            branches <> []
            && List.fold_left (fun acc br -> check_branch lpath br && acc) true branches
          | other ->
            check_branch lpath
              { A.branch_pat = A.PatWild dummy_span; branch_guard = None; branch_body = other }
        in
        let ok =
          leaves <> [] && List.fold_left (fun acc lf -> check_leaf lf && acc) true leaves
        in
        if record then begin
          let vs = List.rev !verdicts in
          let v =
            if ok then Obligation.Proved
            else if List.mem Obligation.Violated vs then settle_refutation ()
            else
              match List.find_opt (fun v -> v <> Obligation.Proved) vs with
              | Some v -> v
              | None -> unbuilt ()
          in
          record_tier2 ~record errctx fd pred v
        end;
        ok
      in
      (match induction_body c.A.fc_body with
      (* ── Shape 1: a constructor-literal body ───────────────────────────────
         The simplest possible case, and one that needs no induction at all:
         there is no recursive call to hypothesise over, so the goal is just the
         predicate with its binder replaced by the constructed term, discharged
         under the measure's own recursion axioms.  This shape used to fall
         through to `false` SILENTLY — Tier 2 is verdict-only — so a
         deliberately wrong postcondition on it reported no obligation of any
         kind.  Checked BEFORE the match shape so the path that already worked
         is reached unchanged. *)
      | A.ECon _ as body ->
        (* Unlike the match shape, this one RECORDS its verdict in the
           obligation ledger.  Tier 2 stays verdict-only in the sense that
           matters — it emits no diagnostic either way — but "attempted" has to
           be distinguishable from "never looked at", and the ledger is the only
           channel that carries that.  Gated on [record] (which the caller
           threads from [emit]) so the pre-pass run does not double-count.
           (Extending the same accounting to the match shape is a separate
           change: it would move counts under every existing Tier 2 fixture, so
           it is deliberately not bundled here.) *)
        let v =
          (* The refutation query exists only to classify a LEDGER verdict, so
             it is pointless on the non-recording pass — and skipping it there
             cannot change the boolean result, since [Violated] and
             [Skipped Solver_undecided] are both "not proven". *)
          match check_tail ~mctx:None ~pat:None ~refute:record ([], body) with
          | Some v -> v
          (* No VC could be built at all — reflection failed somewhere inside
             [check_tail]'s own [reflect_dt tail_e] / [pred_term] plumbing
             (not [smt_of_r], so no leaf sub-expression is ever in hand here).
             [check_tail] cannot distinguish "the TAIL failed to reflect" from
             "the predicate did", but the tail is this shape's subject in the
             same sense a call's actual argument is (Task 2) -- and every
             corpus/fixture case that reaches this arm is a tail failure, e.g.
             a constructor argument that is itself an opaque call. Blaming the
             predicate here would be the same false statement Finding 1 fixed
             at the sibling site above. Same [<predicate>]-placeholder guard,
             falling back to the callee name [self] (this arm's [pred_label]
             equivalent -- [fd.A.fn_name.A.txt] IS [self] here). *)
          | None ->
            let body_display =
              let rendered = pred_str body in
              if rendered <> "<predicate>" then Printf.sprintf "the return expression `%s`" rendered
              else Printf.sprintf "the return expression of `%s`" self
            in
            Obligation.Skipped (Obligation.Unreflectable_subject body_display)
        in
        let v = if record && v = Obligation.Violated then settle_refutation () else v in
        record_tier2 ~record errctx fd pred v;
        v = Obligation.Proved
      (* ── Shape 2: one clause whose whole body matches on a parameter ─────── *)
      | A.EMatch (A.EVar sv, _, _) as mbody when List.mem sv.A.txt params -> (
        match induction_match_adt c sv.A.txt with
        | None -> shape3 mbody
        | Some madt -> shape2 sv.A.txt madt [ ([], mbody) ])
      (* ── Shape 2 under `if`s: the match sits in a branch of a leading `if`
         (`if depth >= 30 do Cons(e, lst) else match lst do ... end end`, the
         HAMT collision-bucket insert).  The same induction; the `if`
         conditions join each tail's path (todo 2026-11-08
         refine-if-before-match-induction). *)
      | body -> (
        match induction_if_match c params body with
        | Some (mparam, madt, leaves) -> shape2 mparam madt leaves
        | None -> shape3 body))

(* =================================================================
   §18 Function-level postcondition entry points and gating
   ================================================================= *)

(* Check every return-position tail of every clause of [fd] against its declared
   return refinement.  Returns true iff ALL of them positively verified (a
   function with no clauses, or a clause with no reachable tail, counts as NOT
   verified — silence is not proof).  [emit] threads through to [check_post].

   A return refinement [check_post] cannot handle at all (a variant-ADT return)
   falls through to [check_post_induction], the Tier 2 path.  That path never
   emits, so this stays the single reporting site.  [emit] IS threaded to it as
   [~record], though: its constructor-literal shape writes an obligation, and
   this function runs twice per refined-return function, so without the thread
   every such postcondition would be counted twice in `--refine-report`. *)
(* Does a predicate apply a built-in set measure (`elts`, `keys`) anywhere? *)
let rec pred_mentions_elts (e : A.expr) : bool =
  match e with
  | A.EApp (A.EVar { A.txt; _ }, args, _) ->
    is_builtin_set_measure txt || List.exists pred_mentions_elts args
  | A.EApp (f, args, _) -> pred_mentions_elts f || List.exists pred_mentions_elts args
  | A.ECon (_, args, _) | A.ETuple (args, _) -> List.exists pred_mentions_elts args
  | A.EField (r, _, _) | A.EAnnot (r, _, _) -> pred_mentions_elts r
  | _ -> false

(* ── `@[assume]`: an ASSUMED postcondition (plan §3.2) ─────────────────────
   Liquid Haskell's `assume`: the declared return refinement propagates to
   every call site WITHOUT a proof, and the body is not checked against it.
   It exists for a contract about a body the checker cannot see into — the
   stdlib `Set` HAMT, whose element set no measure can compute — and is
   counted in the ledger under `trusted`, kind postcondition, so
   `--refine-report` shows exactly how many facts a module takes on faith.
   Distinct from `@[trusted]`, which accepts a SKIP inside `cap verified` and
   never propagates anything. *)
let is_assumed (fd : A.fn_def) : bool = List.mem "assume" fd.A.fn_attrs

(* Every binder occurrence in [e], duplicates kept: `let` and `match`
   patterns, local `fn` names and parameters, lambda parameters.
   [structural_subvars] works by NAME over the whole body, so a component
   name is trusted only when [ambiguous_names] says it is bound exactly once —
   a second binder of the same spelling anywhere (`match zs do Cons(h2, t)`
   after `match xs do Cons(h, t)`), or a parameter of that spelling, makes
   some occurrence of it something other than the component. *)
let rec binder_occurrences (acc : string list) (e : A.expr) : string list =
  let acc =
    match e with
    | A.ELet (b, _) -> pat_binders b.A.bind_pat @ acc
    | A.ELetFn (n, ps, _, _, _) -> n.A.txt :: List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps @ acc
    | A.ELam (ps, _, _) -> List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps @ acc
    | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) -> pat_binders p @ acc
    | A.EMatch (_, brs, _) -> List.concat_map (fun (br : A.branch) -> pat_binders br.A.branch_pat) brs @ acc
    | _ -> acc
  in
  List.fold_left binder_occurrences acc (children e)

(* A lemma's theorem (reflection design §4.3) is checked by a walk of its body
   ([Refine_check.lemma_scratch_verdict]), which sees its `assert`s and its
   lemma calls; the tail engine here sees neither.  Installed by
   [Refine_check] at module init; [false] (not proved) until then.  The
   module path is the gate's ([checking_prefix]). *)
let lemma_verdict : (root:string -> Err.ctx -> A.fn_def -> bool) ref = ref (fun ~root:_ _ _ -> false)

(* The same walk for a result contract that needs the facts in its body
   (todo 2026-11-03-return-contract-ignores-block-facts): the
   predicate is checked at each tail as a call's precondition is, under the
   facts the walk has there (earlier `let`s, lemma calls, `assert`s, and the
   unfolding of a reflected call).  Installed by [Refine_check] at module
   init; [false] until then.  The module path is [lemma_prefix]. *)
let post_walk_verdict : (root:string -> Err.ctx -> A.fn_def -> bool) ref = ref (fun ~root:_ _ _ -> false)

(* The per-tail verdicts of the last [post_walk_verdict] run, a tail the walk
   never reached as a [Skipped].  Empty when the walk did not check the
   contract at all (a local or several clauses). Read by [check_walk_post]
   to tell a violated result from an unproved one. *)
let post_walk_verdicts : Obligation.verdict list ref = ref []

(* At a walked tail, parameter names still have to denote their entry values. *)
let post_walk_parameters_unshadowed (c : A.fn_clause) : bool =
  let params = List.concat_map fnparam_binders c.A.fc_params in
  not (List.exists (fun n -> List.mem n params) (binder_occurrences [] c.A.fc_body))

(* The walk already has typed constructor testers and the tag facts from
   match arms. Use it for scalar contracts that test a parameter's tag. *)
let parameter_tag_post_walk (fd : A.fn_def) binder pred marker : bool =
  match scalar_sort_of_marker marker, fd.A.fn_clauses with
  | Some _, [c] ->
    let param_adts =
      List.filter_map
        (fun fp ->
          Option.map (fun adt -> param_name_of fp, adt)
            (Option.bind (param_ty_of fp) adt_of_decl_ty))
        c.A.fc_params
    in
    let tests_parameter = ref false in
    iter_all
      (function
        | A.EApp (A.EVar f, [A.EVar x], _) when x.A.txt <> binder && x.A.txt <> "_" ->
          (match ctor_of_tester f.A.txt, List.assoc_opt x.A.txt param_adts with
           | Some ctor, Some adt when resolve_tested_ctor (Some adt) ctor <> None ->
             tests_parameter := true
           | _ -> ())
        | _ -> ())
      pred;
    !tests_parameter && post_walk_parameters_unshadowed c
  | _ -> false

(* Does [fd]'s body have something the tail engine does not read, so the walk
   could prove what the engine could not: a statement before a tail, or a tail
   that calls a function.  One clause, and no parameter rebound in the body:
   the walk reads the contract's parameter names at the tail, where a
   rebinding would mean the inner value. *)
let post_walk_candidate (fd : A.fn_def) : bool =
  match fd.A.fn_clauses with
  | [ c ] ->
    let rec blind (e : A.expr) =
      match e with
      | A.EBlock (_ :: _ :: _, _) -> true
      | A.EBlock ([ x ], _) -> blind x
      | A.EIf (_, a, b, _) -> blind a || blind b
      | A.EMatch (_, brs, _) -> List.exists (fun (br : A.branch) -> blind br.A.branch_body) brs
      | A.EProof ((A.PAssertBy _ | A.PExistsBy _), _) -> true
      | A.EApp (A.EVar { A.txt = f; _ }, _, _) -> not (List.mem f predicate_operators)
      | _ -> false
    in
    blind c.A.fc_body
    && post_walk_parameters_unshadowed c
  | _ -> false

(* An input-only universal contract on Unit needs the proof facts at each
   return, but does not need an SMT representation of the returned value. *)
let unit_forall_post (fd : A.fn_def) =
  match fd.A.fn_ret_ty with
  | Some (A.TyRefine (A.TyCon ({ A.txt = "Unit"; _ }, []), binder, pred))
    when March_ast.Bounded_pred.forall_view pred <> None
         && not (expr_mentions_free (binder_name binder) pred)
         && post_walk_candidate fd -> Some pred
  | _ -> None

let assumed_return (fd : A.fn_def) : A.expr option =
  match Option.map unlinear fd.A.fn_ret_ty with
  | Some (A.TyRefine (_, _, pred)) -> Some pred
  | _ -> None

(* Does [check_fn_post_verdict] actually CHECK [fd]'s return refinement —
   file an obligation or produce a verdict — rather than fall through to a
   path that silently files nothing?  The same routing, solver-free, so
   [Refine_audit] cannot report Enforced for a contract the checker never
   looks at.  Since 2026-10-24 Tier 2 checks EVERY body of a signature
   [post_induction_shape] accepts (Shape 3 walks the tails a constructor
   literal or a parameter match does not cover), so only a signature it
   declines -- several clauses, a guard, an unusable predicate, a return
   type with no declared measure -- is unchecked, and that one now files a
   recorded skip instead of nothing. *)
let return_refinement_checked (fd : A.fn_def) : bool =
  List.mem "lemma" fd.A.fn_attrs
  || (is_assumed fd && assumed_return fd <> None)
  || unit_forall_post fd <> None
  ||
  match return_refine_ext fd with
  | None -> post_induction_shape fd <> None
  | Some (_, ret_pred, Some marker) when is_meas_sort marker && not (pred_mentions_elts ret_pred) ->
    post_induction_shape fd <> None
  | Some _ -> true

let rec check_fn_post_verdict ~root errctx ?(emit = true)
    ?(statement_claims = fun (_ : A.expr) -> None) (fd : A.fn_def) : bool =
  (* A local `fn` with a refined return, defined in a clause's top-level block
     (`reverse`'s `go`), is proved first; each one proved joins the contract
     lookup for the functions after it and for the enclosing body (plan step
     2.5).  Checked with [~emit:false]: the walk checks and reports it again
     through [Refine_check.visit_local_fn]. *)
  let locals =
    List.concat_map
      (fun (c : A.fn_clause) ->
        match c.A.fc_body with
        | A.EBlock (es, _) ->
          List.filter_map
            (function
              | A.ELetFn (n, ps, (Some (A.TyRefine _) as rt), body, sp) ->
                Some (n.A.txt, local_fn_def n ps rt body sp)
              | _ -> None)
            es
        | _ -> [])
      fd.A.fn_clauses
  in
  if locals = [] then check_fn_post_verdict_core ~root errctx ~emit ~statement_claims fd
  else
    let lookup =
      List.fold_left
        (fun lookup (n, lfd) ->
          (* No scalar demand hook in this PRE-pass: the module-level [ctx]
             it would run under knows neither the sibling locals nor the
             enclosing parameters a tail call may name.  The walk's own check
             of the local ([Refine_check.visit_local_fn]) runs the hook under
             the local's [ctx] (element-flow phase 3), so a proof there
             reaches the block's later calls; here it only loses one. *)
          if
            with_tail_demand no_tail_demand (fun () ->
                with_post_lookup lookup (fun () -> check_fn_post_verdict ~root errctx ~emit:false lfd))
          then
            let sg = sig_of_fn lfd in
            fun f args -> if f = n then ret_instance sg args else lookup f args
          else fun f args -> if f = n then None else lookup f args)
        !post_lookup locals
    in
    with_post_lookup lookup (fun () -> check_fn_post_verdict_core ~root errctx ~emit ~statement_claims fd)

and check_fn_post_verdict_core ~root errctx ~emit ~statement_claims (fd : A.fn_def) : bool =
  if List.mem "lemma" fd.A.fn_attrs then !lemma_verdict ~root errctx fd
  else
  match assumed_return fd with
  | Some pred when is_assumed fd ->
    if emit then
      Obligation.record
        { Obligation.span = fd.A.fn_name.A.span; callee = fd.A.fn_name.A.txt
        ; predicate = pred_str pred; verdict = Obligation.Trusted
        ; kind = Obligation.Postcondition; inst = None };
    true
  | _ ->
  match unit_forall_post fd with
  | Some pred ->
    check_walk_post ~root errctx ~emit fd pred
      ~unavailable:"a universal Unit contract needs a proof walk for this function"
  | None ->
  match return_refine_ext fd with
  | None -> check_post_induction ~root errctx ~record:emit fd
  (* A LIST return takes the elts path ONLY when its predicate uses `elts`;
     a list contract over an Int measure (`llen(_) == llen(xs) + 1`) keeps
     the Tier 2 induction path it always had, which the elts path cannot
     replace (it never reduces a measure through the recursion). *)
  | Some (_, ret_pred, Some marker) when is_meas_sort marker && not (pred_mentions_elts ret_pred) ->
    check_post_induction ~root errctx ~record:emit fd
  (* An `elts` list contract whose body recurses over a list parameter is
     proved by induction when it can be (plan step 2.3); the elts path below,
     which reports definite failures but never reduces through the
     recursion, still runs when induction does not prove it. *)
  | Some (_, ret_pred, Some marker)
    when is_meas_sort marker && post_induction_checks fd
         && check_post_induction ~root errctx ~record:false fd ->
    (* Recorded here, once: the elts path records its own verdict when it runs
       instead, so the induction attempt itself must not. *)
    if emit then
      Obligation.record
        { Obligation.span = fd.A.fn_name.A.span; callee = fd.A.fn_name.A.txt
        ; predicate = pred_str ret_pred; verdict = Obligation.Proved
        ; kind = Obligation.Postcondition; inst = None };
    true
  | Some (_, ret_pred, Some marker) when is_tuple_adt marker ->
    check_walk_post ~root errctx ~emit fd ret_pred
      ~unavailable:"a tuple result is checked only for a module-level function with one clause"
  | Some (binder, ret_pred, marker) when parameter_tag_post_walk fd binder ret_pred marker ->
    check_walk_post ~root errctx ~emit fd ret_pred
      ~unavailable:"a return contract that tests a parameter's constructor needs a module-level proof walk"
  | Some (binder, ret_pred, marker) ->
    (* [record_sort] must carry only a DECLARED sort name.  A scalar marker
       (`$Bool`) is not one: handing it here would send the return value down
       the record-literal reflection and the datatype preamble, for a sort
       nobody declares. *)
    (* …nor is the opaque `Str` sort a record: a String return takes
       [check_post]'s [string_ret] path (literal minting, `$strlen`), never
       the record-literal reflection. *)
    let record_sort =
      match marker with
      | Some s when not (is_scalar_sort s) && s <> str_sort && not (is_meas_sort s) -> Some s
      | _ -> None
    in
    let string_ret = marker = Some str_sort in
    let list_ret = (match marker with Some s -> is_meas_sort s | None -> false) in
    let clause_ok ~emit (c : A.fn_clause) =
      let sc = List.fold_left scope_add_fnparam [] c.A.fc_params in
      let scalar_env =
        List.map
          (fun fp ->
            let t = param_ty_of fp in
            (param_name_of fp,
             match record_sort_of_param_ty t with
             | Some n -> adt_sort n
             | None ->
               match t with
               | Some (A.TyCon ({ txt = "Pid"; _ }, [_])) when record_sort <> None -> Smt.sdata "Elem"
               | _ -> scalar_sort_of_param_ty t))
          c.A.fc_params
      in
      let base = match c.A.fc_guard with Some g -> [ (g, false) ] | None -> [] in
      (* A tail's inner binders that clash with a parameter are renamed apart
         in its path and in the tail itself ([rename_free]): the VC reads the
         parameters' facts from [sc] and the return predicate over the
         parameters, so an inner `n` must not be the same SMT name. *)
      let pnames = List.concat_map fnparam_binders c.A.fc_params in
      (* A RECORD return reads its simple `let`s inlined ([record_body]):
         no scalar demand hook ([demand] below) connects a let-bound field
         value to its definition there, so `let next = c + n` ahead of
         `{ count: next }` would otherwise leave `next` free. *)
      let body = if record_sort <> None then record_body ~statement_claims c.A.fc_body else c.A.fc_body in
      let tails = tails_bound ~checked_fact:(fun e -> statement_claims e <> None) base [] body in
      (* C1's let form: the `let r = f(args)` bindings in force at each tail
         (same walk, same order), moved by the tail's own clash renaming so a
         binding named like a parameter, or a call over an inner binding
         that shadows one, means what it means in the renamed tail.  An
         incomplete renaming drops the binding (a lost proof only). *)
      let lcs =
        let l = tails_let_calls [] body in
        if List.length l = List.length tails then l else List.map (fun _ -> []) tails
      in
      let ts =
        List.map2
          (fun (p, e, bound) lc ->
            let clash = List.sort_uniq compare (List.filter (fun n -> List.mem n pnames) bound) in
            let env = List.map (fun n -> (n, inner_name n)) clash in
            let let_calls =
              List.filter_map
                (fun (n, rhs) ->
                  match rename_free_checked env rhs with
                  | rhs', true -> Some ((match List.assoc_opt n env with Some n' -> n' | None -> n), rhs')
                  | _, false -> None)
                lc
            in
            let e', complete = rename_free_checked env e in
            (* The hook declines a tail mentioning a [bound] name it would read
               in the parameters' env; a renamed-apart one is in no env, so
               only the names left as they are count.  A tail whose renaming
               could not complete gets no hook at all. *)
            ( rename_path clash p
            , e'
            , (if complete then Some (List.filter (fun n -> not (List.mem n clash)) bound) else None)
            , e
            , let_calls ))
          tails lcs
      in
      (* Only a plain scalar return reaches the scalar demand entry point. *)
      let demand (path, _, bound, _, _) =
        match bound with
        | None -> None
        | Some bound ->
        if record_sort <> None || string_ret || list_ret then None
        else
          Some
            (fun e ->
              !tail_demand ~path ~bound ~params:c.A.fc_params ~sc (binder, ret_pred, marker) e)
      in
      (* A plain scalar return's own sort, for a call tail ([check_post]). *)
      let ret_scalar =
        if record_sort <> None || string_ret || list_ret then None else scalar_sort_of_marker marker
      in
      (* Fold (not List.for_all): every tail must be checked so every
         diagnostic is emitted — short-circuiting would hide errors. *)
      let fn_params =
        List.map (fun fp -> (param_name_of fp, param_ty_of fp)) c.A.fc_params
      in
      ts <> []
      && List.fold_left
           (fun acc (((p, e, _, shown, let_calls) as t), (_, _, bound)) ->
             (* A name the body bound that the tail or its path still
                mentions, and no `let r = f(…)` contract stands for, is
                unconstrained in the query: [opaque_tail]. *)
             let opaque_tail =
               List.exists
                 (fun n ->
                   (not (List.mem_assoc n let_calls))
                   && (Refine_scope.expr_mentions [ n ] shown
                       || List.exists (fun (c, _) -> Refine_scope.expr_mentions [ n ] c) p))
                 bound
             in
             check_post ~root errctx ~span:c.A.fc_span ~record_sort ~scalar_env ~string_ret
               ~list_ret ?demand:(demand t) ~shown ?ret_scalar ~let_calls ~opaque_tail
               ~fn_name:(Some fd.A.fn_name.A.txt) ~emit
               ~record:emit ~fn_params sc binder ret_pred (p, e)
             && acc)
           true (List.combine ts tails)
    in
    let engine ~emit =
      fd.A.fn_clauses <> [] && List.fold_left (fun acc c -> clause_ok ~emit c && acc) true fd.A.fn_clauses
    in
    (* An `Int` result the engine cannot prove gets the walk's check: the
       engine runs quietly first, so its skip and hint are filed only when
       the walk does not prove it either. *)
    if marker <> None || not (post_walk_candidate fd) then engine ~emit
    else if engine ~emit:false then (if emit then ignore (engine ~emit:true); true)
    else if !post_walk_verdict ~root errctx fd then begin
      if emit then
        Obligation.record
          { Obligation.span = (List.hd fd.A.fn_clauses).A.fc_span; callee = fd.A.fn_name.A.txt
          ; predicate = pred_str ret_pred; verdict = Obligation.Proved
          ; kind = Obligation.Postcondition; inst = None };
      true
    end
    else emit && engine ~emit:true

(* A contract checked by the walk alone is proved iff every tail is.
   Otherwise a violated tail is
   reported with an interpreter witness when one confirms it, else as a
   violation without one; anything else is a skip (the walk's own reason when
   it has one). *)
and check_walk_post ~root errctx ~emit (fd : A.fn_def) (ret_pred : A.expr) ~unavailable : bool =
  post_walk_verdicts := [];
  let ok = !post_walk_verdict ~root errctx fd in
  let vs = !post_walk_verdicts in
  if emit then begin
    let verdict =
      if ok then Obligation.Proved
      else if List.mem Obligation.Violated vs then Obligation.Violated
      else
        match List.find_opt (function Obligation.Skipped _ -> true | _ -> false) vs with
        | Some v -> v
        | None -> Obligation.Skipped (Obligation.Unreflectable_subject unavailable)
    in
    if verdict = Obligation.Violated then begin
      let span = match fd.A.fn_clauses with c :: _ -> c.A.fc_span | [] -> fd.A.fn_name.A.span in
      let fname = fd.A.fn_name.A.txt in
      let fn_params =
        match fd.A.fn_clauses with
        | c :: _ -> List.map (fun fp -> (param_name_of fp, param_ty_of fp)) c.A.fc_params
        | [] -> []
      in
      let binder = match return_refine_ext fd with Some (b, _, _) -> b | None -> "_" in
      let rest =
        match Witness.confirm_enumerative ~fn_name:fname ~fn_params ~binder ~ret_pred with
        | Some (args, ret) -> (
          match Witness.render_call fname args, Witness.render_value ret with
          | Some call, Some r -> Printf.sprintf "\n\nbut %s returns %s." call r
          | _ -> "")
        | None -> ""
      in
      let msg, notes = post_violation ~fn_name:(Some fname) ~pred:(pred_str ret_pred) rest in
      Err.report errctx
        { March_errors.Errors.severity = March_errors.Errors.Error
        ; span; message = msg; labels = []
        ; notes; code = March_errors.Errors.Code.return_refinement_violated; fix = None }
    end;
    record_tier2 ~record:true errctx fd ret_pred verdict
  end;
  ok

let check_fn_post ~root errctx (fd : A.fn_def) : unit =
  ignore (check_fn_post_verdict ~root errctx fd)

(* ── Verification gate on postcondition propagation ────────────────────────
   A declared postcondition is only a FACT at a call site if the definition side
   PROVED it.  [check_fn_post] deliberately rejects only a postcondition that can
   never hold, so a merely *unproven* one is legal at the definition — but
   propagated facts are ADDED to the assumption set the call-site VC proves
   against, and a false assumption makes a violation easier to "prove".  An
   unproven postcondition that travelled would therefore be a false-positive
   engine (a stale `{Int | _ < 0}` on a function that returns 6 would flag the
   correct call `takepos(score(5))`).

   So: an unproven postcondition stays legal, it simply does not travel.  This
   pre-pass runs the definition-side check for every refined-return function
   (with diagnostics suppressed) and CLEARS [ret] on every signature that did
   not verify, so [postcond_of] — and hence both propagation sites — see only
   proven facts.

   Why a pre-pass rather than lazy memoization: [postcond_of] is consulted from
   arbitrary call sites during the AST walk, including calls that precede their
   callee's definition and calls that cross module boundaries.  Computing on
   first use would need a key→fn_def index and would still make the *result*
   order-independent only by construction of that index; a pre-pass reuses
   [collect_all_defs]'s own traversal, is order-independent by construction, and
   keeps [visit] unchanged.  Diagnostics are emitted exactly once, later, by
   [check_fn_post] during the walk; the repeated discharge hits the VC cache. 


   Since plan step 2.5 a postcondition check may itself use a callee's
   contract ([post_lookup]), so the gate is a monotone fixpoint: every
   postcondition starts unproven (absent from [defs]), each round checks the
   ones not yet proven with only the contracts proven so far in view, and a
   proof is admitted to [defs] at once.  A contract is therefore never used
   before it is proved, cycles included (neither side of a mutual dependency
   can be proved from the other's unproven contract).  A later round
   re-checks only a function that calls a name proved in the round before. *)
(* A pending refined return: its [defs] key, module path, definition and
   declared signature. *)
type gate_item = string * string * A.fn_def * fn_sig

(* One certified SCC's induction hypothesis (termination phase 3, §4.2): its
   members still pending after the IH-free rounds, and its eligible call
   spans, each with the declaring-name span of the member it calls. *)
type ih_group = { ig_items : gate_item list; ig_at : (A.span, A.span) Hashtbl.t }

(* The files a definition spans: its queries' origin ([Refine.with_origin]). *)
let fn_files (fd : A.fn_def) : string list =
  fd.A.fn_name.A.span.A.file :: List.map (fun (c : A.fn_clause) -> c.A.fc_span.A.file) fd.A.fn_clauses

let gate_unverified_posts_ih ~root ?(allow = fun _ _ -> true)
    ?(ih : (gate_item list -> ih_group list) option) errctx
    (defs : (string, fn_sig option) Hashtbl.t) (decls : A.decl list) : unit =
  let pending = ref [] in
  (* The cleared signature [defs] holds for each pending key, so the IH can
     check that this checker's own name resolution reaches the very member
     the termination graph says the call reaches (physical identity). *)
  let cleared : (string, fn_sig) Hashtbl.t = Hashtbl.create 16 in
  let rec collect prefix decls =
    List.iter
      (function
        | A.DFn (fd, _) ->
          let key = if prefix = "" then fd.A.fn_name.A.txt else prefix ^ "." ^ fd.A.fn_name.A.txt in
          (match Hashtbl.find_opt defs key with
           (* Only a declaration that itself carries a refined return: two
              declarations can share a key (checking `stdlib/list.march`
              directly puts `List`'s functions beside the prelude's own
              unrefined `reverse`), and checking the unrefined one used to
              drop the other's postcondition. *)
           | Some (Some sg) when Option.is_some sg.ret && assumed_return fd <> None ->
             (* Keep the entry (it must still shadow an outer same-named
                function for [resolve_call]); drop the postcondition until it
                is proved. *)
             let c = { sg with ret = None } in
             Hashtbl.replace defs key (Some c);
             Hashtbl.replace cleared key c;
             if allow key fd then pending := (key, prefix, fd, sg) :: !pending
           | _ -> ())
        | A.DMod (name, _, ds, _) ->
          collect (if prefix = "" then name.A.txt else prefix ^ "." ^ name.A.txt) ds
        | _ -> ())
      decls
  in
  collect "" decls;
  let rec calls_of (acc : string list) (e : A.expr) : string list =
    match e with
    | A.EApp (A.EVar { A.txt; _ }, args, _) -> List.fold_left calls_of (txt :: acc) args
    | A.EApp (f, args, _) -> List.fold_left calls_of (calls_of acc f) args
    | A.EBlock (es, _) | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) ->
      List.fold_left calls_of acc es
    | A.ELet (b, _) -> calls_of acc b.A.bind_expr
    | A.ELetFn (_, _, _, body, _) | A.ELam (_, body, _) -> calls_of acc body
    | A.EMatch (x, brs, _) ->
      List.fold_left
        (fun acc (br : A.branch) ->
          let acc = match br.A.branch_guard with Some g -> calls_of acc g | None -> acc in
          calls_of acc br.A.branch_body)
        (calls_of acc x) brs
    | A.EIf (c, t, f, _) -> calls_of (calls_of (calls_of acc c) t) f
    | A.ERestrict (es, b, _) -> calls_of (List.fold_left calls_of acc es) b
    | A.EMock (es, h, b, _) -> calls_of (List.fold_left calls_of acc (es @ [ h ])) b
    | A.EPipe (a, b, _) -> calls_of (calls_of acc a) b
    | A.EAnnot (x, _, _) | A.EField (x, _, _) -> calls_of acc x
    | _ -> acc
  in
  let short key = match String.rindex_opt key '.' with Some i -> String.sub key (i + 1) (String.length key - i - 1) | None -> key in
  (* The module path of the item being checked, for the IH's resolution
     check ([check_group]). *)
  let checking_prefix = ref "" in
  let verdict (_, prefix, fd, _) =
    Refine.with_origin (fn_files fd) @@ fun () ->
    let ctx = { rctx0 with modpath = prefix } in
    let lookup = postcond_of ctx defs in
    checking_prefix := prefix;
    lemma_prefix := prefix;
    with_tail_demand (!tail_demand_of ~root ctx defs) (fun () ->
        with_post_lookup lookup (fun () -> check_fn_post_verdict ~root errctx ~emit:false fd))
  in
  let check ((key, _, _, sg) as item) =
    if verdict item then begin
      Hashtbl.replace defs key (Some sg);
      true
    end
    else false
  in
  (* The names an item's body calls, computed once per definition (found
     again by physical identity: two declarations can share a key and a
     span), and a round's names as a set.  [eligible] and [calls_pending]
     ask "does this item call one of these names" for every pending item in
     every round; walking the body and a name LIST each time made the gate
     quadratic in the pending items, 1.8 s of every run once the stdlib had
     2,700 lemmas, each one a refined return
     (specs/progress/2026-12-23-repl-startup-lemma-modules.md). *)
  let called_memo : (string, (A.fn_def * string list) list) Hashtbl.t = Hashtbl.create 64 in
  let called_of ((key, _, (fd : A.fn_def), _) : gate_item) : string list =
    let seen = Option.value ~default:[] (Hashtbl.find_opt called_memo key) in
    match List.find_opt (fun (fd', _) -> fd' == fd) seen with
    | Some (_, called) -> called
    | None ->
      let called =
        List.concat_map (fun (c : A.fn_clause) -> calls_of [] c.A.fc_body) fd.A.fn_clauses
      in
      Hashtbl.replace called_memo key ((fd, called) :: seen);
      called
  in
  let name_set (names : string list) : (string, unit) Hashtbl.t =
    let t = Hashtbl.create (2 * List.length names + 1) in
    List.iter (fun n -> Hashtbl.replace t n ()) names;
    t
  in
  let calls_one_of (names : (string, unit) Hashtbl.t) (item : gate_item) =
    Hashtbl.length names > 0
    && List.exists (fun n -> Hashtbl.mem names n || Hashtbl.mem names (short n)) (called_of item)
  in
  let eligible (fresh : (string, unit) Hashtbl.t option) (item : gate_item) =
    match fresh with
    | None -> true
    | Some names -> calls_one_of names item
  in
  let names_of proved = List.concat_map (fun (k, _, _, _) -> [ k; short k ]) proved in
  let fresh_of proved = Some (name_set (names_of proved)) in
  (* ── Callee first (2026-11-08) ───────────────────────────────────────────
     In the IH-free rounds an item that calls a still-pending item (itself
     included) is deferred: its callee's contract, or its own hypothesis, is
     not there yet, so the query is all but hopeless, and a hopeless query
     over quantified measure axioms runs to the solver's resource limit.
     Six such attempts in `Set`'s walks doubled the time of every `--check`.
     A deferred item is tried once its callees are proved (the [fresh] rule
     below), in the IH rounds, which assume strictly more, or in the final
     IH-free sweep, which tries every item still pending with no deferral:
     nothing that proved before is lost, only the wasted attempts. *)
  (* [pending_names todo] is built once per round (or per group), on first
     use; [calls_pending] then asks it per item. *)
  let pending_names (todo : gate_item list) = lazy (name_set (names_of todo)) in
  let calls_pending (pending : (string, unit) Hashtbl.t Lazy.t) (item : gate_item) =
    calls_one_of (Lazy.force pending) item
  in
  (* Returns what is still unproved when no round makes progress. *)
  let rec rounds ?(defer = true) (todo : gate_item list) (fresh : (string, unit) Hashtbl.t option) : gate_item list =
    let pending = pending_names todo in
    let proved, rest =
      List.partition
        (fun item -> eligible fresh item && ((not defer) || not (calls_pending pending item)) && check item)
        todo
    in
    if proved <> [] && rest <> [] then rounds ~defer rest (fresh_of proved) else rest
  in
  let rest = rounds (List.rev !pending) None in
  let final_sweep (todo : gate_item list) = if todo <> [] then ignore (rounds ~defer:false todo None) in
  (* ── Termination phase 3: the IH rounds (§4.2) ──────────────────────────
     Only after the IH-free fixpoint has stalled, so a contract that proves
     without the hypothesis is admitted exactly as before.  [ih] decides the
     certified SCCs over the contracts proved so far ([Refine_check]'s
     [ih_prepare]) and returns one group per SCC.  A group is admitted
     ATOMICALLY: every pending member is checked with every member's
     hypothesis at the group's eligible spans, and all are admitted iff all
     prove.  A group that fails is retried only when a contract it calls is
     proved later; an ordinary item is retried as before. *)
  match ih with
  | None -> final_sweep rest
  | Some ih ->
    (* Called even with nothing pending: the element-return gate and the
       walk read the [ih_spans] it fills. *)
    let groups = ih rest in
    let in_group (k, _, _, _) =
      List.exists (fun g -> List.exists (fun (k', _, _, _) -> k' = k) g.ig_items) groups
    in
    let check_group (g : ih_group) (items : gate_item list) =
      let lookup sp f args =
        match Hashtbl.find_opt g.ig_at sp with
        | None -> None
        | Some callee_span -> (
          match
            List.find_opt (fun (_, _, (fd : A.fn_def), _) -> fd.A.fn_name.A.span = callee_span) items
          with
          | None -> None
          | Some (key, _, _, sg) ->
            (* The call must also resolve, by this checker's own rule from the
               module of the function being checked, to that member's
               (cleared) entry: the graph and the checker agree on the callee. *)
            let agrees =
              match
                resolve_call_arity { rctx0 with modpath = !checking_prefix } defs f (List.length args)
              with
              | Some (Some found) -> (
                match Hashtbl.find_opt cleared key with Some c -> found == c | None -> false)
              | _ -> false
            in
            if agrees then instantiate_ret sg args else None)
      in
      let saved = !ih_at in
      ih_at := lookup;
      (* No member is admitted until every member has proved: a member
         admitted early would lend its contract, through the ordinary
         lookup, to a sibling's call that is not an eligible span. *)
      Fun.protect ~finally:(fun () -> ih_at := saved) (fun () -> List.for_all verdict items)
    in
    let rec ih_rounds ?(defer = true) (todo : gate_item list) (fresh : (string, unit) Hashtbl.t option) =
      let admitted = ref [] in
      List.iter
        (fun g ->
          let items = List.filter (fun (k, _, _, _) -> List.exists (fun (k', _, _, _) -> k' = k) todo) g.ig_items in
          (* Callee first here too: a group one of whose members calls a
             pending item OUTSIDE the group waits for it (see [calls_pending]). *)
          let outside =
            pending_names
              (List.filter (fun (k, _, _, _) -> not (List.exists (fun (k', _, _, _) -> k' = k) g.ig_items)) todo)
          in
          if items <> [] && List.exists (eligible fresh) items
             && ((not defer) || not (List.exists (calls_pending outside) items))
             && check_group g items then begin
            List.iter (fun (k, _, _, sg) -> Hashtbl.replace defs k (Some sg)) items;
            admitted := items @ !admitted
          end)
        groups;
      let todo = List.filter (fun (k, _, _, _) -> not (List.exists (fun (k', _, _, _) -> k' = k) !admitted)) todo in
      let pending = pending_names todo in
      let admitted_names = lazy (name_set (names_of !admitted)) in
      (* An ordinary item is retried when it calls a contract admitted in
         this round (a group above) or proved in the round before
         ([fresh]; the first IH round has none: the IH-free rounds already
         tried everything).  Without the second, an item waiting on an
         ordinary item that [check] proved in the previous IH round was
         never retried and stayed unadmitted although every path proved
         (Session.Theory: `compose_msg` waits on `step_msg`, which waits on
         the `present_config` group). *)
      let proved, rest =
        List.partition
          (fun item ->
            (not (in_group item))
            && ((fresh <> None && eligible fresh item) || eligible (Some (Lazy.force admitted_names)) item)
            && ((not defer) || not (calls_pending pending item))
            && check item)
          todo
      in
      let progress = !admitted @ proved in
      if progress <> [] && rest <> [] then ih_rounds ~defer rest (fresh_of progress) else rest
    in
    let rest = if rest <> [] then ih_rounds rest None else [] in
    (* Once the deferring rounds stall, every group still pending is tried
       with its hypothesis and no deferral, then the IH-free sweep. *)
    let rest = if rest <> [] then ih_rounds ~defer:false rest None else [] in
    final_sweep rest

(* The IH-free gate: what every caller outside [Refine_check.check_module]
   (the inference probes) runs. *)
let gate_unverified_posts ~root errctx defs decls = gate_unverified_posts_ih ~root errctx defs decls

