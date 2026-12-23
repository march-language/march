(** Refinement checking, §14–§15: verdict state and precondition checking.

    Moved VERBATIM out of [Refine_check] (R4 of
    [specs/plans/2026-08-28-refine-check-decomposition.md]):

      §14 Verdict state and withdrawal diagnostics
      §15 check_call — precondition checking at a call site

    [check_call] is 1,361 lines and was the single largest definition in the
    compiler.  It is the heart of the pass: for each refined parameter of a
    callee, reflect the actual argument, assemble the facts in scope, and ask
    the solver whether they entail the parameter's predicate.

    Six of the pass's mutable cells live here — [strict_verified],
    [unverified_hinted], [trusted_fn], [enclosing_fn], [enclosing_fn_probe]
    and [promoted_sites] — and all six are written from §21 (the
    declaration walk), which is still in [Refine_check].  They therefore
    reach that writer through [include], as the same ref cells.
    Re-declaring any of them would leave the writer setting a ref nobody
    reads, and since they only ever RELAX or TIGHTEN reporting, an accepting
    corpus would not notice: [strict_verified] turns a skipped obligation
    into an error, and [trusted_fn] suppresses one. [enclosing_fn_probe] is
    the exception — it is test-only instrumentation with no effect on
    reporting; see its own comment.

    Verify changes here against the REJECT corpus
    (`dune build @types-check --force`), not only [scripts/refine-oracle.sh]. *)

include Refine_resolve

(* The `&&` spines of a goal and of the predicate it was reflected from.  When
   the two have the same length, the i-th SMT conjunct came from the i-th
   source conjunct, which is how a per-conjunct verdict gets quoted back in the
   user's own syntax ([Partial_conjunct], and author messages below). *)
let rec smt_conjuncts = function
  | Smt.And (a, b) -> smt_conjuncts a @ smt_conjuncts b
  | t -> [ t ]

let rec pred_conjuncts (e : A.expr) =
  match e with
  | A.EApp (A.EVar { A.txt = "&&"; _ }, [ a; b ], _) -> pred_conjuncts a @ pred_conjuncts b
  | e -> [ e ]

(* The conjuncts of [pred] that a refuted call definitely breaks and whose
   author wrote a message for them (`_ >= 0 else "…"`, [March_ast.Refine_msg]),
   as (source conjunct, message).  [refuted g] answers whether the solver proves
   [g] false here.  A one-conjunct predicate needs no extra query: the call
   already refuted it.  Empty when no conjunct carries a message, so a predicate
   without messages costs no solver time, and when the spines do not line up or
   no single messaged conjunct is refuted on its own (the call breaks only the
   conjunction): the diagnostic then falls back to quoting the whole predicate. *)
let refuted_messages ~(refuted : Smt.term -> bool) ~(goal : Smt.term) (pred : A.expr)
    : (A.expr * string) list =
  let parts = pred_conjuncts pred in
  let with_msg = List.map (fun p -> (p, March_ast.Refine_msg.message_for p)) parts in
  if List.for_all (fun (_, m) -> m = None) with_msg then []
  else
    match with_msg with
    | [ (p, Some m) ] -> [ (p, m) ]
    | _ ->
      let gparts = smt_conjuncts goal in
      if List.length gparts <> List.length parts then []
      else
        List.concat
          (List.map2
             (fun g (p, m) ->
               match m with
               | Some m when refuted g -> [ (p, m) ]
               | _ -> [])
             gparts with_msg)

(* =================================================================
   §14 Verdict state and withdrawal diagnostics
   ================================================================= *)

(* ── `cap verified`: a skipped obligation becomes an error ───────────────── *)
(* March's default stance is DEFINITE FAILURE ONLY — an obligation the checker
   cannot discharge is silence, because a false positive on correct code is the
   cardinal sin here.  A module that writes `cap verified` opts INTO the
   inverse: inside it, "the checker could not verify this" is an error rather
   than silence, so the module's contracts are a guarantee instead of a
   best effort.

   Strictly OPT-IN.  This flag is false unless the decl list currently being
   walked itself contains `cap verified`, and it is saved/restored around every
   nested module by [visit_decls] — so it is scoped exactly like
   [Division_safety]'s `cap no_panic`.  Two consequences worth stating:

     - a `cap verified` module that CALLS an ordinary module does not make the
       callee's module strict; only obligations RAISED at call sites lexically
       inside the strict decl list escalate; and
     - inheritance into nested modules is deliberately NOT done.  bin/main.ml
       prepends the entire standard library as sibling `DMod` decls of the
       entry module's own decls, so an inherited flag would turn every stdlib
       module strict the moment one user module asked for verification. *)
let strict_verified = ref false

(* Whether this decl list has already been told that some contract in it went
   unverified. Scoped and restored exactly like [strict_verified].

   The default stance is "definite failure only" — an undecidable obligation
   stays silent rather than risk a false positive on correct code. That is the
   right default, but silence is indistinguishable from "checked and fine": a
   reader who never learns the checker gave up believes a contract is enforced
   when it is not, and `cap verified` (the opt-in that turns exactly this
   silence into an error) is only discoverable if you already know to look for
   it. One hint per decl list names the first such contract and points at the
   escalation — enough to be findable, not so much that a module with many
   undecidable predicates becomes a wall of text. *)
let unverified_hinted = ref false

(* Scoped exactly like [strict_verified], but to a single `fn` rather than a
   decl list: true while [visit_fn] is walking a function whose [fn_attrs]
   carry `@[trusted]`.  Consulted only by [check_call]'s [note] — see there for
   why [check_post] does not (yet) need to. *)
let trusted_fn = ref false

(* The function whose body is being walked, set and restored by [visit_fn]
   exactly as [trusted_fn] is.  A ref rather than a [call_ctx] field because
   it is not a fact channel: it never shadows, never retires on rebinding, and
   adding it to the record would touch all three construction sites in
   refine_check.ml for a value none of them varies. *)
let enclosing_fn : A.fn_def option ref = ref None

(* Test-only observation hook: when set, [visit_fn] invokes it with [fd]
   immediately after setting [enclosing_fn], so a test can sample the ref
   DURING the walk rather than only after it — the walk's own [None]
   default is otherwise indistinguishable from a ref that was never
   populated at all. Production cost is one [match] against [None]. Never
   set outside a test. *)
let enclosing_fn_probe : (A.fn_def -> unit) option ref = ref None

(* Call sites this walk PROMOTED to a demonstrated failure, in emission order:
   the call span the warning was reported at, the enclosing function's
   qualified name, and the [fn_def] itself.

   Drained AFTER the walk by [Precond_infer.attach_promoted_fixes], never
   during it.  [Precond_infer.suggest] is [Ob.with_scratch @@ fun () -> …] and
   every probe inside it re-walks a hypothesis tree through
   [Refine_check.visit_decls]: calling it from here would reset the obligation
   ledger this walk is filling, refill the per-call-site verdict index from a
   speculative contract, and re-enter [strict_verified] / [trusted_fn] /
   [unverified_hinted] / [enclosing_fn] underneath their own save/restore
   frames.  So the promotion below emits its message unchanged and only
   RECORDS the site; the suggestion — and the machine-applicable fix it
   carries — is attached afterwards, when nothing is mid-walk.

   Cleared by [check_module] (§21) alongside the ledger, so a prior module's
   sites can never leak into this one's. *)
let promoted_sites : (A.span * string * A.fn_def) list ref = ref []

(* A lemma whose theorem the solver refuted (reflection design §4.3): set by
     [Refine_check].  Given the lemma definition and the solver's model, it decodes
   the model onto the lemma's parameters and evaluates the theorem in the
   interpreter; [Some input] (rendered `n = -1`) when the theorem is false
   there.  A lemma claims its theorem for every input inside its parameters'
   refinements, so one such input is a definite failure, wherever in the body
   the model came from. *)
let lemma_counterexample : (A.fn_def -> (string * string) list -> string option) ref = ref (fun _ _ -> None)

(* Lemmas a confirmed counterexample refutes (declaration -> failing tail and input).  Only
   recorded here; the verdict is left as it was, so the gate's rounds and L4
   are unchanged, and the lemma pass reports it ([Refine_check]). *)
let lemma_refuted : (A.span * string, A.span * string) Hashtbl.t = Hashtbl.create 8

(* Does [e] ever APPLY the function spelled [name]?  Applications only: a bare
   mention (`let f = List.length`) is not a guard, and counting it would let an
   unrelated line decide what a call site is told. *)
let expr_applies (name : string) (e : A.expr) : bool =
  let found = ref false in
  iter_all
    (fun e ->
      match e with
      | A.EApp (A.EVar n, _, _) when n.A.txt = name -> found := true
      | _ -> ())
    e;
  !found

(* Does [e] apply [name] TO THE VARIABLE [subject], counting only a FREE
   occurrence of [subject] — one not captured by an intervening binder of the
   same name?  Stricter than [expr_applies] on purpose — see condition 3 of
   [alias_withdrawal_cause]: a guard on some OTHER list says nothing about
   this call's argument, so `List.length(zs) > 0` guarding `head(ys)` must
   not be read as a guard on `ys`.  Compared by NAME rather than
   structurally, because the same variable read at two source positions
   carries two different spans and would never compare equal.

   The FREE restriction exists because [guard_applies] below uses this in an
   ACCEPTING position: "this guard applies the withdrawn spelling to the
   subject" is evidence FOR an attribution, so a shadow-blind, discard-only
   walk (the shape [expr_mentions] above uses, built on [iter_all]) would be
   a wrong attribution here, not merely a vague one.  `if check(fn ys ->
   List.length(ys) > 0, zs) do head(ys) …` must not read as "the guard
   applies List.length to ys": the guard's `ys` is the lambda's own
   parameter, and the guard says nothing about the outer `ys` that `head`'s
   argument names.  Mirror image of the laundered-path bug fixed 2026-07-31
   (probe PE, see [expr_mentions_free] above) — same fix, one level of AST
   deeper because the thing that must stay free is the ARGUMENT reference,
   not the applied function's own name.  Modeled on [expr_mentions_free]'s
   traversal shape (sequential [EBlock] scoping, lambda/[let fn] parameter
   capture, match-arm binder capture) rather than sharing code with it: the
   two walk for different things (a free mention of a name vs. a free
   argument to an application) and a shared abstraction would be a worse
   trade than the duplication. *)
let rec expr_applies_to_free (name : string) (subject : string) (e : A.expr) : bool =
  let free = expr_applies_to_free name subject in
  let any = List.exists free in
  let binds ps = List.mem subject ps in
  let pbinds ps = List.exists (fun (p : A.param) -> p.A.param_name.A.txt = subject) ps in
  match e with
  | A.EVar _ -> false
  | A.ELit _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> false
  | A.EApp (f, args, _) ->
    (match f with
     | A.EVar n
       when n.A.txt = name
            && List.exists (function A.EVar v -> v.A.txt = subject | _ -> false) args ->
       true
     | _ -> false)
    || free f || any args
  | A.ECon (_, args, _) | A.EAtom (_, args, _) | A.ETuple (args, _) -> any args
  | A.ELam (ps, body, _) -> if pbinds ps then false else free body
  | A.EBlock (es, _) ->
    (* Sequential: a `let` (or `let fn`) rebinding [subject] shadows the REST
       of the block, but its own RHS still sees the outer [subject]. *)
    let rec go = function
      | [] -> false
      | e :: rest ->
        free e
        ||
        (match e with
         | A.ELet (b, _) when binds (pat_binders b.A.bind_pat) -> false
         | A.ELetFn (n, _, _, _, _) when n.A.txt = subject -> false
         | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) when binds (pat_binders p) -> false
         | _ -> go rest)
    in
    go es
  | A.ELet (b, _) -> free b.A.bind_expr
  | A.ELetFn (n, ps, _, body, _) ->
    if n.A.txt = subject || pbinds ps then false else free body
  | A.ELetQ (p, e1, e2, _) | A.ELetStar (p, e1, e2, _) ->
    free e1 || (if binds (pat_binders p) then false else free e2)
  | A.EMatch (subj, brs, _) ->
    free subj
    || List.exists
         (fun (br : A.branch) ->
           if binds (pat_binders br.A.branch_pat) then false
           else
             (match br.A.branch_guard with Some g -> free g | None -> false)
             || free br.A.branch_body)
         brs
  | A.ERecord (fs, _) -> List.exists (fun (_, v) -> free v) fs
  | A.ERecordUpdate (r, fs, _) -> free r || List.exists (fun (_, v) -> free v) fs
  | A.EField (r, _, _) -> free r
  | A.EIf (c, t, el, _) -> any [ c; t; el ]
  | A.ERestrict (es, b, _) -> any (es @ [ b ])
  | A.EMock (es, h, b, _) -> any ((es @ [ h ]) @ [ b ])
  | A.ECond (arms, _) -> List.exists (fun (c, b) -> free c || free b) arms
  | A.EPipe (a, b, _) | A.ESend (a, b, _) -> free a || free b
  | A.EAnnot (e, _, _) | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _) | A.ERefineMsg (e, _, _)
  | A.EDbg (Some e, _) -> free e
  | A.EProof (p, _) -> List.exists free (A.proof_children p)

(* ── Attributing a skip to a withdrawn alias ───────────────────────────────
   A withdrawn alias is only ONE of the reasons an obligation can go
   undischarged, and a wrong attribution is worse than a vague one: it sends
   the author to rename a binding that had nothing to do with their problem,
   and it hides the real cause.  So this is deliberately conjunctive — all
   four conditions, or we keep the honest general message:

   1. the reason is [Solver_undecided] or one of its syntactic refinements,
      [Unconstrained_subject] or [Partial_conjunct] (see [Undecided.diagnose]).
      A withdrawal cannot cause any other skip: it removes an ASSUMPTION, so
      the VC is still built, still well-sorted, and still reaches the solver
      — it just arrives without the fact that would have discharged it, which
      is exactly what [Unconstrained_subject] also names from the syntax
      alone, and [Partial_conjunct] names for one conjunct of a goal that
      splits.  An unreflectable predicate or a sort conflict failed strictly
      earlier, for reasons the alias cannot touch — and neither does
      [Opaque_application], which describes the GOAL's own shape, not the
      assumption set a withdrawal thins.  Where both could describe the same
      skip, the withdrawal wins: it names a decision made elsewhere in the
      unit, which is more actionable than "nothing constrains it".
   2. the predicate actually mentions the measure the alias routes to.  A
      withdrawn `len` alias is irrelevant to `{Int | _ != 0}`.
   3. a POSITIVE path condition applies the withdrawn spelling TO THIS
      OBLIGATION'S OWN SUBJECT.  Each half of that is load-bearing, and the
      first version of this test had neither:

        - "to this subject", because `if List.length(zs) > 0 do head(ys) …`
          is not a guard on `ys`.  Delete the competing binding and that
          program is STILL undischarged — which is the proof that the
          withdrawal was not the cause.  Blaming it sends the author to rename
          something irrelevant, while the general message's "guard the call"
          is the correct advice.
        - "positive", because in `if List.length(ys) > 0 do 0 else head(ys) end`
          the guard does not fail to prove the predicate — it DISPROVES it.
          With the binding removed that program reports a real refinement
          violation, so "the guard proved nothing" would dress a genuine bug in
          the user's code up as a story about a nested module.  We cannot
          report the violation ourselves (the alias is withdrawn, so nothing
          reflects either way), but we can decline to misdescribe it.

      Without this conjunct the attribution would also fire on every unguarded
      call in a module that merely CONTAINS a competing definition — the
      relabel-everything failure this fix must not become.
   4. the withdrawn spelling measures the same KIND of thing as the subject:
      `List.length` for a list subject, `String.byte_size` /
      `string_byte_length` for a String one.  All three route to the single
      name `len`, so condition 2 cannot separate them on its own, and a
      withdrawn `List.length` was being blamed for an undischarged
      `{String | len(_) > 0}` — naming a list definition that could not
      possibly have mattered.

   Condition 3 accepts the guard in two spellings, and only two.  DIRECT: the
   condition itself applies the withdrawn spelling to the subject.  LAUNDERED
   through exactly one `let`: the condition mentions a name that [lets] maps
   to an application, and THAT application applies the withdrawn spelling to
   the subject — `let n = List.length(ys)` then `if n > 0` is the same author
   intent, stopped by the same withdrawal, so it earns the same sentence.
   The laundered check runs [expr_applies_to_free] against the recorded RHS with
   the obligation's own subject, never against the let-bound name: `let n =
   List.length(zs)` guarding a call about `ys` fails it exactly as the direct
   `if List.length(zs) > 0` does.  [lets] is shadow-disciplined by [visit]
   (see [launder]), so a rebinding of either the laundering name or the
   collection between the `let` and the guard has already retired the entry
   before this function ever sees it.

   Note the asymmetry with the gates themselves: THEY resolve doubt by
   suppressing (silence is safe).  This resolves doubt by staying general,
   because the thing being chosen here is a sentence, and an over-confident
   sentence is a lie.  The cost is coverage: a guard laundered through a CHAIN
   of locals (`let a = List.length(ys)` then `let n = a`), applied to a
   non-variable actual, or established in a caller, falls back to the general
   message.  That is the right trade — this reason exists to explain one
   specific confusion, not to claim every skip. *)
(* ── Condition 5: the guard, read as a fact, must ENTAIL the predicate ─────
   Condition 3 (below, [guard_applies]) only asks whether the guard applies
   the withdrawn spelling to this obligation's own subject — not whether it
   would have PROVED the goal.  `List.length(ys) >= 0` applies the spelling
   to `ys` exactly as `List.length(ys) > 0` does, but it is a tautology over
   a non-negative measure: it entails nothing about the goal `len(ys) > 0`,
   so that call is skipped with or without the withdrawal.  Blaming the
   withdrawal there sends the author to fix an import that was never the
   cause — the harm this conjunct exists to prevent.

   The check is a small syntactic interval-entailment over `==`/`!=`/`<`/
   `<=`/`>`/`>=` against an integer literal, modeled on
   [Division_safety.path_proves_nonzero]'s `dual`/`flip`/`proves` shape
   (extended there to boolean connectives): normalise both sides to `X op n`
   with `X` the measure application (or, laundered, the name it was bound
   to), read each as a half-open/closed interval of integers, and ask
   whether the guard's interval is a SUBSET of the predicate's.  `!=` is not
   convex — no single interval represents "everything but n" — so it never
   entails anything here; that is a missed proof, not a wrong one.

   Where the shapes do not match this pattern at all (anything but a single
   comparison against a literal on one side), entailment is UNDECIDED, and
   per the fail-closed stance of this whole function, undecided means "do
   not blame the withdrawal" — a generic `solver-undecided` message is a
   smaller error than sending the author to fix an unrelated import. *)
let alias_withdrawal_cause ~(pred : A.expr) ~(subject : A.expr option)
    ~(subject_is_str : bool) ~(path : (A.expr * bool) list) ~(lets : launder)
    (r : Obligation.reason) : withdrawal option =
  match (r, subject) with
  | ( ( Obligation.Solver_undecided
      | Obligation.Unconstrained_subject _
      | Obligation.Partial_conjunct _ )
    , Some (A.EVar sn) ) ->
    let guard_applies (w : withdrawal) (cond : A.expr) : bool =
      (* FREE occurrence only, on both the direct condition and the laundered
         RHS: this is an ACCEPTING position, so a shadow-blind, discard-only
         walk would be the wrong tool on either path — a lambda parameter in
         the guard that merely collides with the subject's own name must not
         read as evidence (review 2026-07-31, probe PE, and its mirror image
         on the direct path). *)
      expr_applies_to_free w.wd_spelling sn.A.txt cond
      || List.exists
           (fun (m, rhs) ->
             (* Application entries only: [lets] also carries `let`-bound
                LAMBDAS (for abstract-refinement instantiation), which are
                never a laundered guard. *)
             (match rhs with A.EApp _ -> true | _ -> false)
             && expr_mentions_free m cond && expr_applies_to_free w.wd_spelling sn.A.txt rhs)
           lets
    in
    (* `a op b` <=> `b (flipped op) a` — used to normalise to `X op n`.  (No
       `dual`/negation step is needed here, unlike
       [Division_safety.path_proves_nonzero]: the caller below already
       filters to a POSITIVE path entry before [guard_discharges] runs — see
       condition 3's own "NEGATED guard" tests — so [cond] is always a fact
       read at face value, never one that needs de-negating first.) *)
    let flip = function
      | "<" -> ">" | ">" -> "<" | "<=" -> ">=" | ">=" -> "<="
      | op -> op (* == and != are symmetric *)
    in
    (* `X op n`, read as a closed-or-half-open integer interval.  [None] for
       either bound means unbounded on that side; [None] for the whole thing
       means "not a convex interval" (only `!=`). *)
    let interval_of op n : (int option * int option) option =
      match op with
      | ">"  -> Some (Some (n + 1), None)
      | ">=" -> Some (Some n, None)
      | "<"  -> Some (None, Some (n - 1))
      | "<=" -> Some (None, Some n)
      | "==" -> Some (Some n, Some n)
      | _ -> None
    in
    let interval_subset (lo1, hi1) (lo2, hi2) =
      let lo_ok =
        match lo2 with
        | None -> true
        | Some l2 -> (match lo1 with Some l1 -> l1 >= l2 | None -> false)
      in
      let hi_ok =
        match hi2 with
        | None -> true
        | Some h2 -> (match hi1 with Some h1 -> h1 <= h2 | None -> false)
      in
      lo_ok && hi_ok
    in
    (* Is [e] the predicate's own measure application (`len(_)`, `len(xs)`,
       …)?  Any application of the withdrawn measure name suffices — a
       parameter predicate has exactly one subject to measure. *)
    let is_measured_pred (w : withdrawal) (e : A.expr) : bool =
      match e with A.EApp (A.EVar n, _, _) -> n.A.txt = w.wd_measure | _ -> false
    in
    (* Read [pred] itself as `measure(subject) op n`.  Computed once per
       withdrawal candidate — [pred] does not vary with [cond]. *)
    let atomic_cmp (is_subject : A.expr -> bool) (e : A.expr) : (string * int) option =
      match e with
      | A.EApp (A.EVar op0, [ a; b ], _)
        when List.mem op0.A.txt [ "=="; "!="; "<"; "<="; ">"; ">=" ] -> (
        match b with
        | A.ELit (A.LitInt n, _) when is_subject a -> Some (op0.A.txt, n)
        | _ -> (
          match a with
          | A.ELit (A.LitInt n, _) when is_subject b -> Some (flip op0.A.txt, n)
          | _ -> None))
      | _ -> None
    in
    (* Does some subterm of [e] compare the withdrawn measure applied to the
       FREE subject against a literal, in a way that ENTAILS `(op2, n2)`
       (already known to be [pred]'s own comparison)?  Mirrors
       [expr_applies_to_free]'s shadow-respecting descent — same cases, same
       shadowing rules for the SUBJECT name (`sn`) — because this is asking
       the same question ("does the withdrawn spelling apply to the free
       subject somewhere in here") plus one more thing: not just THAT it
       applies, but WHAT the surrounding comparison says.  A guard buried
       inside an opaque call (`check(fn q -> List.length(ys) > 0, zs)`) still
       has a genuine, entailing comparison at that free position — nesting
       inside a call this pass cannot otherwise reason about must not by
       itself defeat entailment, or a case [guard_applies] already accepted
       ("a FREE occurrence … still attributes") would regress.  A lambda
       parameter that collides with the SUBJECT's name still closes off
       descent into that lambda's body, exactly as [expr_applies_to_free]
       already does — that is the discipline probe PE pinned, and this walk
       must not reopen it.

       [is_subject] reads a SECOND name channel besides the subject —
       [lets], the laundering table — and that channel needs its own
       shadow discipline: `let n = List.length(ys); if n >= 0 && any_pos(zs,
       fn n -> n > 0) do head(ys) …` must not read the LAMBDA's own `n` as
       the laundered length just because the string "n" is a laundering key
       somewhere in scope.  [shadowed] carries every name any binder passed
       on the way down has rebound (lambda/`let`/`let fn`/`let?`/match-arm),
       independent of whether that name happens to be the subject; a
       laundering lookup that hits a shadowed name is retired exactly as a
       path fact would be (see [path_shadow]) rather than trusted. *)
    let rec exists_discharging (w : withdrawal) (op2, n2) ~(shadowed : string list)
        (e : A.expr) : bool =
      let recur ?(bind = []) e = exists_discharging w (op2, n2) ~shadowed:(bind @ shadowed) e in
      let any ?(bind = []) es = List.exists (recur ~bind) es in
      let binds ps = List.mem sn.A.txt ps in
      let pbinds ps = List.exists (fun (p : A.param) -> p.A.param_name.A.txt = sn.A.txt) ps in
      let param_names ps = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
      let is_subject e =
        match e with
        | A.EApp (A.EVar n, args, _) ->
          n.A.txt = w.wd_spelling
          && List.exists (function A.EVar v -> v.A.txt = sn.A.txt | _ -> false) args
        | A.EVar { A.txt = m; _ } when not (List.mem m shadowed) -> (
          match List.assoc_opt m lets with
          | Some (A.EApp (A.EVar n, args, _)) ->
            n.A.txt = w.wd_spelling
            && List.exists (function A.EVar v -> v.A.txt = sn.A.txt | _ -> false) args
          | _ -> false)
        | _ -> false
      in
      let cmp_here =
        match atomic_cmp is_subject e with
        | Some (op1, n1) -> (
          match (interval_of op1 n1, interval_of op2 n2) with
          | Some i1, Some i2 -> interval_subset i1 i2
          | _ -> false)
        | None -> false
      in
      cmp_here
      ||
      match e with
      | A.EVar _ -> false
      | A.ELit _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> false
      | A.EApp (f, args, _) -> recur f || any args
      | A.ECon (_, args, _) | A.EAtom (_, args, _) | A.ETuple (args, _) -> any args
      | A.ELam (ps, body, _) -> if pbinds ps then false else recur ~bind:(param_names ps) body
      | A.EBlock (es, _) ->
        (* Sequential, like [expr_applies_to_free]'s own [EBlock] case: a
           `let` (or `let fn`/`let?`) rebinding the SUBJECT shadows the rest
           of the block exactly as there (the [binds]/[sn.A.txt] checks
           below, unchanged); a `let` rebinding a LAUNDERING key instead
           retires that key from [is_subject]'s lookup for the rest of the
           block, via [shadowed], without discarding the whole branch — the
           subject itself may still be free elsewhere. *)
        let rec go (shadowed : string list) = function
          | [] -> false
          | e :: rest ->
            exists_discharging w (op2, n2) ~shadowed e
            ||
            (match e with
             | A.ELet (b, _) when binds (pat_binders b.A.bind_pat) -> false
             | A.ELetFn (n, _, _, _, _) when n.A.txt = sn.A.txt -> false
             | (A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _)) when binds (pat_binders p) -> false
             | A.ELet (b, _) -> go (pat_binders b.A.bind_pat @ shadowed) rest
             | A.ELetFn (n, _, _, _, _) -> go (n.A.txt :: shadowed) rest
             | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) -> go (pat_binders p @ shadowed) rest
             | _ -> go shadowed rest)
        in
        go shadowed es
      | A.ELet (b, _) -> recur b.A.bind_expr
      | A.ELetFn (n, ps, _, body, _) ->
        if n.A.txt = sn.A.txt || pbinds ps then false
        else recur ~bind:(n.A.txt :: param_names ps) body
      | A.ELetQ (p, e1, e2, _) | A.ELetStar (p, e1, e2, _) ->
        recur e1 || (if binds (pat_binders p) then false else recur ~bind:(pat_binders p) e2)
      | A.EMatch (subj, brs, _) ->
        recur subj
        || List.exists
             (fun (br : A.branch) ->
               let bs = pat_binders br.A.branch_pat in
               if binds bs then false
               else
                 (match br.A.branch_guard with Some g -> recur ~bind:bs g | None -> false)
                 || recur ~bind:bs br.A.branch_body)
             brs
      | A.ERecord (fs, _) -> List.exists (fun (_, v) -> recur v) fs
      | A.ERecordUpdate (r, fs, _) -> recur r || List.exists (fun (_, v) -> recur v) fs
      | A.EField (r, _, _) -> recur r
      | A.EIf (c, t, el, _) -> any [ c; t; el ]
      | A.ERestrict (es, b, _) -> any (es @ [ b ])
      | A.EMock (es, h, b, _) -> any ((es @ [ h ]) @ [ b ])
      | A.ECond (arms, _) -> List.exists (fun (c, b) -> recur c || recur b) arms
      | A.EPipe (a, b, _) | A.ESend (a, b, _) -> recur a || recur b
      | A.EAnnot (e, _, _) | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _) | A.ERefineMsg (e, _, _)
      | A.EDbg (Some e, _) -> recur e
      | A.EProof (p, _) -> List.exists recur (A.proof_children p)
    in
    (* [pred] itself may be a top-level conjunction (`len(_) >= 0 && len(_) >
       0`), which is exactly the shape [Partial_conjunct] names: one conjunct
       can hold on the encoder's own axioms (`len(_) >= 0` needs no guard at
       all) while another is the one the withdrawn alias actually would have
       discharged.  [atomic_cmp] only recognises a single comparison, so
       flatten [pred]'s `&&` spine here — same split [pred_spine] performs
       at the promotion arm below, over the same [pred] (== [rp.pred]),
       so the rendered fragments line up with [Partial_conjunct]'s own
       [held]/[missing] strings, which [pred_str] produced from that exact
       spine. *)
    let rec pred_conjuncts (e : A.expr) : A.expr list =
      match e with
      | A.EApp (A.EVar { A.txt = "&&"; _ }, [ a; b ], _) -> pred_conjuncts a @ pred_conjuncts b
      | e -> [ e ]
    in
    (* Does the guard fact [cond] — already known to apply [w]'s spelling to
       this subject, and already filtered to a POSITIVE path entry by the
       caller below — actually ENTAIL the relevant conjunct(s) of [pred]?
       The laundered spelling (`if n > 0 …` after `let n = List.length(ys)`)
       is handled by substituting the laundering name's bound expression in
       wherever [cond] free-mentions it, one hop only — mirroring
       [guard_applies]'s own laundered arm.

       [Partial_conjunct]'s [missing] is precisely the part the solver did
       NOT discharge — [held] proved some other way (an axiom, most often),
       so a guard that only reaches a HELD conjunct says nothing about
       whether the withdrawal stopped anything: that was the round 4 review
       finding (probe `ProbeA` — `len(_) >= 0 && len(_) < 5` under the same
       withdrawn `List.length`, where the guard `List.length(ys) > 0`
       entails only the axiom-held `len(_) >= 0`, leaves the missing
       `len(_) < 5` untouched, and the prior version of this function still
       said `alias-withdrawn`).  So for [Partial_conjunct], restrict the
       conjuncts under test to [missing] ONLY, and require the guard to
       discharge EVERY missing conjunct that even mentions the withdrawn
       measure — not just one — or a guard covering only part of a
       multi-conjunct [missing] would send the reader to rename a binding
       that silences nothing.  A [missing] with no measured conjunct at all
       means the withdrawal cannot be the cause; fail closed (`[]` is not
       vacuously "all discharged").

       [Solver_undecided] and [Unconstrained_subject] are not
       conjunct-diagnosed — they carry no [missing] to restrict to — so they
       keep the ORIGINAL whole-predicate test unchanged: a real match on
       [pred] itself, `None` (never attributed) the moment [pred] is not a
       single comparison. *)
    let guard_discharges (w : withdrawal) (cond : A.expr) : bool =
      let discharges_one (op2, n2) =
        exists_discharging w (op2, n2) ~shadowed:[] cond
        || List.exists
             (fun (m, rhs) ->
               expr_mentions_free m cond && exists_discharging w (op2, n2) ~shadowed:[] rhs)
             lets
      in
      match r with
      | Obligation.Partial_conjunct { missing; _ } ->
        let measured_missing =
          pred_conjuncts pred
          |> List.filter (fun c -> List.mem (pred_str c) missing)
          |> List.filter_map (atomic_cmp (is_measured_pred w))
        in
        measured_missing <> [] && List.for_all discharges_one measured_missing
      | _ -> (
        match atomic_cmp (is_measured_pred w) pred with
        | None -> false
        | Some cmp -> discharges_one cmp)
    in
    List.find_opt
      (fun w ->
        w.wd_str = subject_is_str
        && expr_applies w.wd_measure pred
        && List.exists
             (fun (cond, negated) ->
               (not negated) && guard_applies w cond && guard_discharges w cond)
             path)
      !withdrawals
  (* A non-variable actual (`head(f(xs))`) carries no name a guard could be
     matched against, so we cannot show the guard was about THIS value. *)
  | _ -> None

(* ── Check one refined parameter at a call site ──────────────────────────── *)
(* [path] is the path context: conditions known true here, each tagged with
   whether it is negated (the else-branch of an `if`). *)
(* What the refined value being checked IS, for diagnostics only.  `Argument` is
   a real call's actual; `Bound_expr` is the right-hand side of an annotated
   `let`, which reaches this function through a SYNTHESIZED one-parameter
   [fn_sig] (see [check_let_annotation]).  The obligation itself is identical —
   "does this expression satisfy this predicate" — but "argument does not
   satisfy precondition" reads as nonsense at a `let`, where the author called
   nothing, so the two user-facing messages branch on this. *)
type check_subject =
  | Argument
  | Bound_expr
  (* A refined CALLABLE passed where a function type is expected (`apply(g, 0)`
     with `g : ({Int | n > 0}) -> Int` and `apply : (Int -> Int, Int) -> Int`).
     The obligation is contravariant subtyping at the pass site: the expected
     domain must imply the callable's own parameter refinement, for every
     value.  It reaches this function as a call `g($cb_x)` on a fresh
     symbolic argument that carries the expected domain's refinement (or
     `true`, when the domain is unrefined and so promises nothing), so the
     machinery is unchanged and only the wording branches — "argument does not
     satisfy precondition" would send the reader looking for an argument that
     was never written. *)
  | Callback_domain
  (* A container-typed VARIABLE passed (or returned, or bound) where a
     container with a refined element type is expected: `g(xs)` with
     `xs : List({Int | _ >= 0})` and `g(ys : List({Int | _ > 0}))`.  The
     obligation is element subtyping — the variable's own element refinement
     must imply the expected one for every element — phrased as a check on a
     fresh symbolic element `$elem` carrying the variable's refinement, so
     it shares [Callback_domain]'s definite-failure rule: `$elem` has no
     other constraint, so a model is a real element the caller may hold.
     Container subtyping, 2026-09-13. *)
  | Element_domain
  (* A callable passed where an arrow with a refined CODOMAIN is expected
     (`apply(pos_fn, 1)` with `apply(f : Int -> {Int | _ > 0})`): the
     callable's own proved return refinement must imply the expected
     codomain for every value, on a fresh symbolic result `$r` whose only
     constraint is that return refinement — the same definite-failure rule.
     P3 design §1c, 2026-09-13. *)
  | Callback_codomain
  (* A recursive call's TERMINATION METRIC (termination design §3.4): the
     obligation is phrased as a call to a synthetic signature whose one
     refined parameter states "the callee's metric at these arguments is
     lexicographically below the caller's at entry, with a `0 <=` component"
     ([Refine_term.decreases_sig]).  It is filed with kind [Termination], never
     reported as a violation, and raises no diagnostic of its own: the
     termination pass words `termination_unproved` itself, for an annotated
     unit only (decision D2).  A failure is [Skipped (Not_decreasing cx)]. *)
  | Decreases
  (* A lemma's theorem at one tail of its body, or a static `assert` inside a
     lemma (reflection design §4.3): phrased, like [Decreases], as a call to a
     synthetic signature whose one refined parameter is the goal.  It raises
     no `refinement_unverified` of its own: the lemma pass words
     `lemma_unproved` once, at the lemma.  A refutation is reported as usual. *)
  | Lemma_goal

(* Span of an expression, for pointing a diagnostic at ONE argument instead of
   the whole call. [refinecheck] does not depend on [march_typecheck], so this
   mirrors its [span_of_expr] rather than importing it; only the forms that can
   appear in argument position need to be precise, and anything unlisted falls
   back to the caller-supplied call span (never a dummy, which would render as
   a phantom location at line 0). *)
let arg_span (fallback : A.span) : A.expr -> A.span = function
  | A.ELit (_, sp) | A.EApp (_, _, sp) | A.ECon (_, _, sp)
  | A.ETuple (_, sp) | A.ERecord (_, sp) | A.EField (_, _, sp)
  | A.EIf (_, _, _, sp) | A.ERestrict (_, _, sp) | A.EMock (_, _, _, sp) | A.EPipe (_, _, sp) | A.EAnnot (_, _, sp)
  | A.EBlock (_, sp) | A.EMatch (_, _, sp) | A.ELam (_, _, sp)
  | A.EAtom (_, _, sp) -> sp
  | A.EVar name -> name.A.span
  | _ -> fallback

(* =================================================================
   §15 check_call — precondition checking at a call site
   ================================================================= *)

(* The environment [check_call] discharges an obligation IN, as opposed to the
   obligation itself.  Every field is threaded unchanged through the whole of
   [visit]'s walk of one call node, so bundling them stops a twelve-parameter
   signature from having to be re-read at each of the three call sites — and
   gives each thread a place to say what it is, which is the documentation
   this function has never had.

   The four things that differ per obligation stay explicit parameters:
   [~span] / [~callee] (which call), [sg] / [args] (its signature and actuals)
   and [rp] (which refined parameter of it), plus [?subject] / [?verdict_out],
   which only the `let`-annotation caller sets. *)
type call_ctx = {
  root : string;
      (* Project root — passed to [Refine.discharge] so the SMT bridge can
         place its scratch files and resolve solver configuration. *)
  errctx : Err.ctx;
      (* Diagnostic sink.  [check_call] is a REPORTING site: every exit path
         records an outcome through [note], and violations are emitted here. *)
  postcond :
    string -> A.expr list -> (string * A.expr * string option) option;
      (* Return refinement of a callee, by name and actuals — how a nested
         call's postcondition becomes a premise for this one.  Always
         [postcond_of ctx defs] at every call site; it is a parameter rather
         than a direct call because [rctx]/[defs] are not in scope here. *)
  path : (A.expr * bool) list;
      (* Path facts: the guards (and their polarity) reaching this call site.
         One of the two fact channels — see the shadowing discipline note in
         §10: a name rebound in between must retire from BOTH this and
         [sc], or a stale fact proves a goal about a different value. *)
  lets : launder;
      (* Laundering `let`s: bindings whose RHS lets a guard about one name be
         re-attributed to another.  Retires on rebinding of either the key or
         any name its RHS mentions. *)
  sc : scope;
      (* The other fact channel: refined locals and parameters in scope, name
         -> (binder, predicate, sort). *)
  re : recenv;
      (* Record-typed variables in scope, name -> SMT sort name, so a
         predicate's `v.field` projections can be resolved through that
         sort's selectors. *)
  binds : (string * A.span) list;
      (* Caller names -> their BINDING-site spans ([rctx.binds]), read with
         [caller_sort_at] to give a caller value its typechecked sort instead
         of the `Int` default.  Shadowed exactly like [sc]. *)
  demand :
    (call_ctx -> span:A.span -> A.expr -> string * A.expr * string option
     -> [ `Na | `Proved | `Unproved of Obligation.reason ])
    option;
      (* A scalar demand on a CALL subject that did not reflect, discharged
         over the callee's sources (design 2026-10-18 element-flow follow-ups,
         phase 2, §3: `need_pos(Option.unwrap_or(o, 1))`).  [None] where no
         container env exists (the pass-site checks, a unit fixture).  Takes
         the [call_ctx] it is called with, so the closure reads the very
         channels [check_call] was given: a shadowed context (a `let`
         annotation, a lambda tail) must not be discharged against the
         unshadowed one.  [`Na] leaves the obligation's skip as it was. *)
}

(* ── Counterexample wording (plan 2026-11-02 §F4 point 3) ──────────────
   "for example, when `k` is `-1` and `n` is `3`": the values the solver
   found, in source syntax, each named as the program names it. *)
let join_when (parts : string list) : string option =
  match List.rev parts with
  | [] -> None
  | [ x ] -> Some ("for example, when " ^ x)
  | last :: rest -> Some ("for example, when " ^ String.concat ", " (List.rev rest) ^ " and " ^ last)

(* A witness-confirmed assignment ([Witness.confirm_precond]). *)
let example_of_entries (entries : (string * March_eval.Eval_types.value) list) : string option =
  let rs =
    List.map
      (fun (n, v) -> Option.map (fun s -> Printf.sprintf "`%s` is `%s`" n s) (Witness.render_value v))
      entries
  in
  if List.for_all Option.is_some rs then join_when (List.map Option.get rs) else None

(* The raw model, when no witness confirmed it.  A pass-site obligation's
   subject is the synthetic `$cb_x` ([Refine_check.fresh_cb_arg]): the value
   the passed function would be given.  Other synthetic names (`$`) are
   rendered by [render_model_entry], whose phrasing never names one. *)
let example_of_model ~(callee : string) ~(subject : check_subject) (model : (string * string) list) : string =
  let plain k =
    k <> "" && (match k.[0] with 'a' .. 'z' | '_' -> true | _ -> false)
    && String.for_all (fun c -> match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) k
  in
  let parts =
    List.map
      (fun (k, v) ->
        if k = "$cb_x" && subject = Callback_domain then
          Printf.sprintf "`%s` is given `%s`" callee (pretty_smt_value v)
        (* A later parameter of a multi-parameter callable
           ([Refine_check.fresh_cb_arg_n]): `$cb_x2` is the second. *)
        else if subject = Callback_domain && String.length k > 5 && String.sub k 0 5 = "$cb_x"
                && int_of_string_opt (String.sub k 5 (String.length k - 5)) <> None then
          Printf.sprintf "`%s`'s argument %s is `%s`" callee (String.sub k 5 (String.length k - 5)) (pretty_smt_value v)
        (* An element obligation's subject ([Refine_check.check_elements]). *)
        else if k = "$elem" then Printf.sprintf "an element is `%s`" (pretty_smt_value v)
        else if plain k then Printf.sprintf "`%s` is `%s`" k (pretty_smt_value v)
        else Printf.sprintf "`%s`" (render_model_entry (k, v)))
      (visible_model model)
  in
  Option.value ~default:"" (join_when parts)

(* [inner] lies inside [outer] (same file). *)
let span_within (inner : A.span) (outer : A.span) : bool =
  inner.A.file = outer.A.file
  && (inner.A.start_line, inner.A.start_col) >= (outer.A.start_line, outer.A.start_col)
  && (inner.A.end_line, inner.A.end_col) <= (outer.A.end_line, outer.A.end_col)

let check_call_stage (cx : call_ctx) ~span ~(callee : string) ?(subject = Argument)
    ?(kind = Obligation.Precondition)
    ?(goal_scope_facts = false) ?(entry_label : string option)
    ?(verdict_out : Obligation.verdict option ref option)
    (sg : fn_sig) (args : A.expr list) (rp : rparam) : unit =
  (* Destructured to the names the body has always used: this is a signature
     change, not a rewrite of 1,361 lines. *)
  let { root; errctx; postcond; path; lets; sc; re; binds; demand = _ } = cx in
  let quantified = March_ast.Bounded_pred.contains rp.pred
    || List.exists (fun (_, (_, q, _)) -> March_ast.Bounded_pred.contains q) sc
    || List.exists (fun (q, _) -> March_ast.Bounded_pred.contains q) path in
  scope_fact_dropped := false;
  (* A lemma body's pattern links (§4.3), read by stage 2 only; the `$link:`
     facts themselves translate to nothing, so stage 1 is unchanged. *)
  Reflect_state.links :=
    List.filter_map
      (fun ((f : A.expr), _) ->
        match f with
        | A.EApp (A.EVar { A.txt = m; _ }, [ A.EVar b; A.EVar x ], _)
          when String.starts_with ~prefix:Reflect_state.link_prefix m -> (
          match String.split_on_char ':' (String.sub m 6 (String.length m - 6)) with
          | [ k; i ] -> Option.map (fun i -> (b.A.txt, x.A.txt, k, i)) (int_of_string_opt i)
          | _ -> None)
        | _ -> None)
      path;
  (* A Bool local bound to a comparison or connective (`let ok = k < 5`,
     recorded in [lets], which retires it when `ok` or anything it mentions
     is rebound) is read as that predicate in a path condition, so `if ok`
     constrains `k` exactly as `if k < 5` does (re-review of fece9d212).  A
     self-mentioning entry is skipped: its RHS names the OLD binding. *)
  let path =
    let rec unlaunder (depth : int) (e : A.expr) : A.expr =
      if depth > 8 then e
      else
        match e with
        | A.EVar { A.txt = x; _ } ->
          (match List.assoc_opt x lets with
           | Some rhs when predicate_shaped rhs && not (expr_mentions [ x ] rhs) -> unlaunder (depth + 1) rhs
           | _ -> e)
        | A.EApp ((A.EVar { A.txt = ("&&" | "||" | "not"); _ } as hd), xs, sp) ->
          A.EApp (hd, List.map (unlaunder depth) xs, sp)
        | _ -> e
    in
    List.map (fun (c, neg) -> (unlaunder 0 c, neg)) path
  in
  let subject_noun =
    match subject with
    | Argument -> "argument"
    | Bound_expr -> "bound expression"
    | Callback_domain -> "expected function type's domain"
    | Element_domain -> "container's elements"
    | Callback_codomain -> "passed function's return"
    | Decreases -> "recursive call's metric"
    | Lemma_goal -> "lemma's theorem"
  in
  let obligation_noun =
    match subject with
    | Argument -> "precondition"
    | Bound_expr -> "type annotation"
    | Callback_domain -> "its parameter refinement"
    | Element_domain -> "the expected element refinement"
    | Callback_codomain -> "the expected codomain refinement"
    | Decreases -> "the termination metric"
    | Lemma_goal -> "the goal"
  in
  let name_pos = List.mapi (fun i n -> (n, i)) sg.param_names in
  (* A CALLER-scope name whose declared type is a record (see [recenv]).  Such a
     name is declared into the record's datatype sort by [path_resolve_field];
     every other producer must therefore refuse to declare it `Int`, or the VC
     declares one symbol at two sorts and z3 answers with an `(error …)` that
     desynchronises the shared `z3 -in` channel — silently disabling refinement
     checking for the rest of the compilation. *)
  let is_recvar name = List.mem_assoc name re in
  let actual_of_name name =
    match List.assoc_opt name name_pos with
    | Some i -> List.nth_opt args i
    | None -> None
  in
  (* Is the callee parameter called [name] declared String? *)
  let str_pos = List.mapi (fun i b -> (i, b)) sg.param_str in
  let name_is_str name =
    match List.assoc_opt name name_pos with
    | Some i -> (match List.assoc_opt i str_pos with Some b -> b | None -> false)
    | None -> false
  in
  (* The SCALAR sort a callee parameter (and hence the actual passed to it)
     lives at.  `Int` unless the callee declared it `Bool`. *)
  let scalar_at_idx i =
    match List.nth_opt sg.param_scalar i with Some s -> s | None -> Smt.SInt
  in
  let scalar_of_name name =
    match List.assoc_opt name name_pos with Some i -> scalar_at_idx i | None -> Smt.SInt
  in
  (* The refined value's own scalar sort, read from its refinement's base type.
     [rp.sort] and [sg.param_scalar] are computed from the same declared type,
     so they agree; this spelling also covers a synthesized callback sig. *)
  let self_scalar = scalar_sort_or_int rp.sort in
  (* Every exit below records an outcome.  All but one of them are silent to the
     USER by design (the definite-failure stance: only a predicate that can
     never hold is reported); silent to the LEDGER is what this fixes, so a
     contract that checks nothing is distinguishable from one that passes.
     Recording is observation-only — it must never alter control flow. *)
  let proof_query = ref None and replay = ref None in
  let capture = !March_refine.Solver.proof_diagnostics && not (is_stdlib_source_file span.A.file) in
  let note_plain verdict =
    (* Re-attribute BEFORE recording, not just in the error text: the ledger is
       what `--refine-report` prints, and a ledger that disagrees with the
       diagnostic is a second thing to be confused by. *)
    let verdict, cause =
      match verdict with
      | Obligation.Skipped _ when subject = Decreases || subject = Lemma_goal -> (verdict, None)
      | Obligation.Skipped r ->
        (* The obligation's own SUBJECT — the actual passed at [rp.idx].  Read
           here rather than taken from the enclosing [self_actual] because
           [note] is in scope before that binding, and because a missing
           argument must simply mean "no attribution". *)
        (match
           alias_withdrawal_cause ~pred:rp.pred
             ~subject:(List.nth_opt args rp.idx)
             ~subject_is_str:(rp_is_str rp) ~path ~lets r
         with
         | Some w -> (Obligation.Skipped (Obligation.Alias_withdrawn w.wd_spelling), w.wd_span)
         | None -> (verdict, None))
      | _ -> (verdict, None)
    in
    (* `@[trusted]` accepts a SKIP as an assertion, recorded as its own verdict
       rather than escalated — see [trusted_fn].  This must run before the
       verdict is recorded (not just before the escalation match below), or
       the ledger would say `Skipped` while the diagnostic behaved as if it
       were `Trusted`.  A [Violated] is deliberately untouched: it never
       reaches this branch because it is not a [Skipped _] to begin with — a
       predicate the solver proved can never hold is a bug in the annotation,
       not an incompleteness `@[trusted]` may wave through. *)
    let verdict =
      match verdict with
      | Obligation.Skipped _ when !trusted_fn -> Obligation.Trusted
      | _ -> verdict
    in
    (* Demand transport (design 2026-10-20 §1.3): the predicate in the
       CALLER's scope, when every formal it mentions other than the checked
       parameter itself is passed a plain variable or literal. *)
    let inst =
      let own = List.nth_opt sg.param_names rp.idx in
      let mentioned =
        List.filter
          (fun (n, _) -> Some n <> own && n <> rp.binder && expr_mentions [ n ] rp.pred)
          name_pos
      in
      let env =
        List.map
          (fun (n, i) ->
            match List.nth_opt args i with
            | Some ((A.EVar _ | A.ELit _) as a) -> Some (n, a)
            | _ -> None)
          mentioned
      in
      if List.for_all Option.is_some env then
        Some (pred_str (subst_params (List.filter_map Fun.id env) rp.pred))
      else None
    in
    let detail =
      if capture then
        Some { Obligation.subject = None; facts = proof_source_facts sc path;
               queries = Option.to_list !proof_query; replay = !replay }
      else None
    in
    Obligation.record ?detail
      { Obligation.span; callee; predicate = pred_str rp.pred; verdict
      ; kind; inst };
    Option.iter (fun r -> r := Some verdict) verdict_out;
    (* …except inside a `cap verified` module, where a skip is the very thing
       the user asked to be told about (see [strict_verified]).  `Proved` and
       `Violated` are unaffected: the latter already reported itself.  A
       [Skipped] that was just turned into [Trusted] above no longer matches
       here, which is how `@[trusted]` suppresses the escalation. *)
    match verdict with
    (* A termination obligation words no diagnostic here (see [Decreases]). *)
    | _ when subject = Decreases || subject = Lemma_goal -> ()
    | Obligation.Skipped r when !strict_verified ->
      (* The remedy depends on the reason.  The generic advice below is worse
         than useless for a withdrawn alias — "guard the call" is what the
         author already did — so that case gets its own note, naming the
         binding to rename and, when we found it, where it is. *)
      let remedy =
        match r with
        | Obligation.Alias_withdrawn spelling ->
          let where =
            match cause with
            | Some (sp : A.span) when sp.A.file <> "" ->
              Printf.sprintf " (%s:%d)" sp.A.file sp.A.start_line
            | Some (sp : A.span) -> Printf.sprintf " (line %d)" sp.A.start_line
            | None -> ""
          in
          Printf.sprintf
            "note: at least one binding of `%s` in this compilation unit%s \
             withdrew the alias for the WHOLE unit, including this call — the \
             gate is unit-global and syntactic, so it does not matter whether \
             that binding could ever win here.  There may be others: renaming \
             or moving every one of them out of this unit restores the alias, \
             and restating the fact as a refinement avoids the guard entirely"
            spelling where
        | _ ->
          (match subject with
           | Argument ->
             "note: guard the call or strengthen what is known here, rewrite \
              the predicate into the fragment the checker supports, or remove \
              `cap verified` from this module — it asks for every obligation \
              to be discharged"
           | Bound_expr ->
             "note: bind an expression the checker can see satisfies this \
              annotation, weaken the annotation, or remove `cap verified` from \
              this module — it asks for every obligation to be discharged"
           | Callback_domain ->
             "note: refine the domain of the expected function type so it \
              implies the passed function's own parameter refinement, weaken \
              that refinement, or remove `cap verified` from this module — it \
              asks for every obligation to be discharged"
           | Element_domain ->
             "note: refine the container's declared element type so it implies \
              the expected element refinement, build the container from \
              elements the checker can see, or remove `cap verified` from this \
              module — it asks for every obligation to be discharged"
           | Decreases | Lemma_goal -> ""
           | Callback_codomain ->
             "note: declare (and prove) a return refinement on the passed function \
              that implies the expected codomain, weaken the expected codomain, or \
              remove `cap verified` from this module — it asks for every obligation \
              to be discharged")
      in
      Err.error ~code:Err.Code.refinement_unverified errctx ~span
        (display_measures
           (Printf.sprintf
              "`cap verified` module: cannot verify %s `%s` on `%s` (%s: %s)\n%s"
              obligation_noun (pred_str rp.pred) callee (Obligation.reason_name r)
              (Obligation.reason_detail r) remedy))
    (* Outside `cap verified`, a skip stays non-fatal. A DIAGNOSED cause is
       specific and actionable, so it reports at every call site; the residual
       reasons keep the once-per-module throttle, whose rationale — "advice
       repeated per call site would be worse than silence" — is about a
       message that says the same thing everywhere. "Nothing in scope
       constrains `n`" and "`_ >= 0` held here, `_ < len(xs)` did not" are
       different facts about different calls, so suppressing the second
       because the first already printed is a bug, not the throttle working.
       A withdrawn alias is excluded from both halves: it has its own
       dedicated explanation and is not the checker running out of road. *)
    | Obligation.Skipped r
      when (not !strict_verified)
           && (match r with
               | Obligation.Alias_withdrawn _ -> false
               | Obligation.Unconstrained_subject _
               | Obligation.Message_unresolved _
               | Obligation.Opaque_application _
               | Obligation.Actor_effect_unproved _
               | Obligation.Partial_conjunct _
               | Obligation.Parametric_source_unproved _
               | Obligation.Accumulator_base_unproved _
               | Obligation.Accumulator_step_unproved _
               | Obligation.Abstract_too_weak _
               | Obligation.Abstract_uninstantiated _
               | Obligation.Unreflectable_subject _
               (* Now that this reason carries a payload naming the specific
                  failing sub-expression (Task 3), it is a specific, actionable
                  fact about THIS call site, not a message that repeats
                  verbatim everywhere — so it reports per-site like the other
                  named reasons above, not throttled. *)
               | Obligation.Unreflectable_predicate _
               | Obligation.Reflect_fuel _
               | Obligation.Reflect_budget -> true
               (* Throttled with the residual family, not reported per site
                  with the diagnosed ones: the sentence is a fact about the
                  PREDICATE's shape, so it reads identically at every call
                  site of the same callee — which is exactly the case the
                  throttle exists for. *)
               | Obligation.Nonlinear_goal
               | Obligation.Refuted_unconfirmed
               | Obligation.Not_decreasing _
               | Obligation.Solver_undecided
               | Obligation.Sort_conflict
               | Obligation.Float_sort_gate -> not !unverified_hinted) ->
      (match r with
       | Obligation.Nonlinear_goal
       | Obligation.Refuted_unconfirmed
       | Obligation.Not_decreasing _
       | Obligation.Solver_undecided
       | Obligation.Sort_conflict
       | Obligation.Float_sort_gate -> unverified_hinted := true
       | Obligation.Message_unresolved _
       | Obligation.Unconstrained_subject _
       | Obligation.Opaque_application _
               | Obligation.Actor_effect_unproved _
       | Obligation.Partial_conjunct _
       | Obligation.Parametric_source_unproved _
       | Obligation.Accumulator_base_unproved _
       | Obligation.Accumulator_step_unproved _
       | Obligation.Abstract_too_weak _
       | Obligation.Abstract_uninstantiated _
       | Obligation.Unreflectable_subject _
       | Obligation.Unreflectable_predicate _
       | Obligation.Reflect_fuel _
       | Obligation.Reflect_budget
       | Obligation.Alias_withdrawn _ -> ());
      let body =
        match r with
        | Obligation.Unconstrained_subject _
        | Obligation.Message_unresolved _
        | Obligation.Opaque_application _
               | Obligation.Actor_effect_unproved _
        | Obligation.Partial_conjunct _
        | Obligation.Parametric_source_unproved _
        | Obligation.Accumulator_base_unproved _
        | Obligation.Accumulator_step_unproved _
        | Obligation.Abstract_too_weak _
        | Obligation.Abstract_uninstantiated _
        | Obligation.Unreflectable_subject _
        | Obligation.Unreflectable_predicate _
        | Obligation.Reflect_fuel _
        | Obligation.Reflect_budget ->
          Printf.sprintf "%s `%s` on `%s` was NOT verified here.\n%s"
            obligation_noun (pred_str rp.pred) callee (Obligation.reason_detail r)
        | Obligation.Nonlinear_goal
        | Obligation.Refuted_unconfirmed
        | Obligation.Not_decreasing _
        | Obligation.Solver_undecided
        | Obligation.Sort_conflict
        | Obligation.Float_sort_gate
        | Obligation.Alias_withdrawn _ ->
          (* Hard-wrapped near 78 columns. The renderer does not reflow, so a
             single long line is left to the terminal to break wherever it
             happens to run out of width — mid-token, and differently in every
             window. *)
          Printf.sprintf
            "%s `%s` on `%s` was NOT verified here.\n\
             reason: %s — %s\n\
             note: March reports only definite failures, so a contract it \
             cannot decide\n\
             is accepted in silence. Add `cap verified` to this module to make \
             every\n\
             unverifiable obligation an error instead; `--refine-report` lists \
             them all."
            obligation_noun (pred_str rp.pred) callee
            (Obligation.reason_name r) (Obligation.reason_detail r)
      in
      Err.hint ~code:Err.Code.refinement_unverified errctx ~span (display_measures body)
    | _ -> ()
  in
  (* A skip inside a hot-reload migration is decided by running it (see
     [Witness.confirm_migration]): its parameter is every old value the
     runtime can hand it, so an input whose result the new build rejects is a
     definite failure, reported as one, with the input. *)
  let migration_counterexample () =
    if subject <> Argument || is_stdlib_source_file span.A.file then None
    else
      match !enclosing_fn with
      | None -> None
      | Some fd ->
        let fname = fd.A.fn_name.A.txt in
        let actor =
          Witness.last_segment
            (match String.index_opt fname '_' with
             | Some _ ->
               let suffix = match Witness.is_migration_fn fd with
                 | Some `State -> "_migrate_state" | Some `Msg -> "_migrate_msg" | None -> "" in
               String.sub fname 0 (String.length fname - String.length suffix)
             | None -> fname)
        in
        (* The obligation must be on the new build's own state or message:
           `Tally`'s record literal, or a `Tally` message constructor.  A
           helper record built along the way is not what the runtime hands
           the new code, and its field need not share a name with a state
           field by accident. *)
        let owner_is_actor q = String.lowercase_ascii (Witness.last_segment q) = actor in
        let site =
          match Witness.is_migration_fn fd with
          | Some `State when owner_is_actor callee ->
            Option.map (fun f -> Witness.State_field f) (List.nth_opt sg.param_names rp.idx)
          | Some `Msg ->
            let qual = match String.rindex_opt callee '.' with
              | Some i -> Some (String.sub callee 0 i) | None -> None in
            if (match qual with Some q -> owner_is_actor q | None -> true) then
              Some (Witness.Msg_arg { ctor = callee; idx = rp.idx; names = sg.param_names })
            else None
          | _ -> None
        in
        Option.bind site (fun site ->
            Witness.confirm_migration ~fn:fd ~site ~pred:rp.pred ~binder:rp.binder)
  in
  let note verdict =
    match verdict with
    | Obligation.Skipped _ when not !trusted_fn -> (
      match migration_counterexample () with
      | None -> note_plain verdict
      | Some (fname, old, ret) ->
        note_plain Obligation.Violated;
        let what, where =
          match Witness.is_migration_fn (Option.get !enclosing_fn) with
          | Some `State ->
            ( "a state the new actor rejects",
              match List.nth_opt sg.param_names rp.idx with
              | Some f -> Printf.sprintf " (field `%s`)" f
              | None -> "" )
          | _ -> ("a message the new handler rejects", "")
        in
        let short = Witness.last_segment fname in
        (match List.assoc_opt short !Hcr_baseline.derived with
         | Some fields ->
           (* A derived migration (M11): the user wrote no function, so the
              error is about the state change, at the field. *)
           let field = List.nth_opt sg.param_names rp.idx in
           let span =
             match Option.bind field (fun f -> List.assoc_opt f fields) with
             | Some sp -> sp
             | None -> span
           in
           Err.report errctx
             { Err.severity = Err.Error; span; labels = []; code = Err.Code.refinement_violated;
               fix = None;
               message =
                 display_measures
                   (Printf.sprintf
                      "A running `%s` can hold a state this version rejects.\n\n\
                       `%s` requires  %s%s\n\
                       but the running state %s would become %s"
                      callee callee (pred_str rp.pred) where old ret);
               notes =
                 [ Printf.sprintf
                     "the compiler derived `%s` from the deployed state: it keeps every old \
                      field, takes each field a `migrate` clause gives from it, and gives each \
                      other new field its `init` value"
                     short;
                   Printf.sprintf
                     "change the `migrate` clause, or write `%s` yourself, to convert the old values"
                     short ] }
         | None ->
        Err.error ~code:Err.Code.refinement_violated errctx ~span
          (display_measures
             (Printf.sprintf
                "`%s` can produce %s.\n\n\
                 `%s` requires  %s%s\n\
                 but %s(%s) returns %s"
                (Witness.last_segment fname) what callee (pred_str rp.pred) where
                (Witness.last_segment fname) old ret))))
    | _ -> note_plain verdict
  in
  match List.nth_opt args rp.idx with
  | None -> ()
  | Some self_actual ->
    let decls = ref [] and assume = ref [] in
    (* Assumptions the ENCODER emits about its own representation — a
       well-formedness axiom true of every value at a sort, not a fact
       derived from anything the user wrote (a path guard, a declared
       refinement, a callee's proven postcondition).  `len$x >= 0` is the
       running example: [measure_of_var] asserts it unconditionally as a
       side effect of reflecting `len(_)` even when there is NO guard at
       all, so `vc.assumptions` always mentions the subject's measure
       symbol — which made [Undecided.diagnose]'s "nothing constrains it"
       check trivially, permanently false for every `len`-measured subject.
       [user_assume] mirrors [assume] but omits exactly these: every
       `assume := … :: !assume` site in this function pushes to BOTH unless
       it is one of the three well-formedness sites marked [push_structural]
       below (the measure-application non-negativity axiom, at its three
       emission points).  [diagnose] is handed a VC built from
       [user_assume]'s content, run through the identical wellsortedness/
       float-rewrite pipeline as [assume] — never the raw list, and never a
       shape-based filter over [assume] itself, which would silently drop a
       genuine user guard that happens to look like `len(xs) >= 0`. *)
    let user_assume = ref [] in
    let push_user (t : Smt.term) : unit =
      assume := t :: !assume;
      user_assume := t :: !user_assume
    in
    let push_user_list (ts : Smt.term list) : unit =
      assume := ts @ !assume;
      user_assume := ts @ !user_assume
    in
    (* A well-formedness axiom about the encoder's OWN representation — see
       [user_assume]'s comment.  Marked at its emission site, where the
       encoder knows what it is emitting, rather than pattern-matched by
       shape later: that would risk swallowing a genuine user fact that
       happens to have the same shape (an explicit `len(xs) >= 0` guard,
       say), and it would rot silently the moment the encoder started
       emitting a differently-shaped axiom. *)
    let push_structural (t : Smt.term) : unit = assume := t :: !assume in
    (* ── Caller-scope scalar sorts ─────────────────────────────────────────
       A path condition mentions CALLER variables and reflects each to
       `Const name`; so does an argument that IS that variable.  The two must
       agree on a sort, or the VC declares one symbol twice and z3 rejects it.
       The only names whose sort this call pins are the ones it passes to a
       parameter of known scalar sort, so those are recorded here and consulted
       by every caller-namespace producer.  A name not listed keeps the
       pre-existing default, `Int`. *)
    let caller_scalar : (string, Smt.sort) Hashtbl.t = Hashtbl.create 4 in
    List.iteri
      (fun i a ->
        match a with
        | A.EVar { A.txt = x; _ } ->
          let s = scalar_at_idx i in
          if s <> Smt.SInt then Hashtbl.replace caller_scalar x s
        | _ -> ())
      args;
    (* ── Caller sorts from the typechecker (design B2/B3) ──────────────────
       A caller name's sort as the typechecker recorded it at its BINDING
       site ([binds] -> [caller_sort_at]); [None] when no type table was
       handed in, the binder recorded no span, or the type has no sort here.
       A record name is never answered: records keep their [recenv] route.
       The answer is ROUTED, never folded into [caller_scalar] wholesale:
       [caller_scalar_of n <> SInt] means "a non-Int SCALAR" to the three
       measure-refusal guards, so only `Bool`/`Float` reach it; a `String`
       goes to the `Str` constants ([caller_is_str]). *)
    let caller_sort_of name : Smt.sort option =
      if is_recvar name then None
      else
        match Option.bind (List.assoc_opt name binds) caller_sort_at with
        | Some s -> Some s
        (* No table answer: a REFINED binder in scope still says its sort, in
           its marker — `s : {String | …}`, `b : {Bool | …}`, a measured
           datatype.  [sc] is shadow-disciplined like [binds], so the entry
           is this very binding's.  An `Int` marker says nothing new. *)
        | None ->
          (match List.assoc_opt name sc with
           | Some (_, _, Some m) when m = str_sort -> Some (Smt.sdata str_sort)
           | Some (_, _, Some m) when is_meas_sort m ->
             let adt =
               String.sub m (String.length meas_sort_prefix)
                 (String.length m - String.length meas_sort_prefix)
             in
             Some (adt_sort adt)
           | Some (_, _, m) ->
             (match scalar_sort_of_marker m with
              | Some ((Smt.SBool | Smt.SFloat) as srt) -> Some srt
              | _ -> None)
           | None -> None)
    in
    let caller_scalar_of name =
      match Hashtbl.find_opt caller_scalar name with
      | Some s -> s
      | None ->
        (match caller_sort_of name with
         | Some ((Smt.SBool | Smt.SFloat) as s) -> s
         | _ -> Smt.SInt)
    in
    (* A caller name the typechecker says is a `String`, while the string
       encoding is available (the same gate [reflect_str] applies) and no
       callee parameter already pinned it to a scalar sort. *)
    let caller_is_str name =
      (not (Hashtbl.mem caller_scalar name))
      && string_len_available ()
      && caller_sort_of name = Some (Smt.sdata str_sort)
    in
    (* A caller name the typechecker (or its refinement marker) says is a
       registered, non-record datatype: its datatype sort name.  Never a name
       a callee parameter pinned to a scalar sort (every consumer tests the
       string registry first). *)
    let caller_dt name : string option =
      if Hashtbl.mem caller_scalar name then None
      else
        match caller_sort_of name with
        | Some (Smt.SData (adt, _))
          when adt <> str_sort && Hashtbl.mem adt_ctors adt && not (is_record_sort adt) ->
          Some adt
        | _ -> None
    in
    (* Attach the (expensive) datatype/quantifier preamble ONLY to VCs that
       actually reference an axiomatised measure; a plain Int/Bool VC pays no
       axiom cost.  Set when [resolve_measure] reflects an axiom measure. *)
    let uses_axiom = ref false in
    (* ADT sorts a constructor tester ranged over; their datatype declarations
       are attached to this VC's preamble. *)
    let adt_sorts = ref [] in
    (* ── Per-VC string state ────────────────────────────────────────────────
       [str_names] records every constant declared into the `Str` sort, so a
       later reflection of the same March variable agrees on its sort and
       [resolve_measure_app] can tell a string term from a list term.
       [str_lit_tbl] maps each DISTINCT literal to its constant, so the same
       literal reflects to the same symbol and distinct literals are asserted
       distinct.  [uses_string] decides whether this VC gets the string
       preamble — the same "attach only when actually used" discipline the
       measure preamble follows. *)
    let str_lit_tbl : (string, string) Hashtbl.t = Hashtbl.create 4 in
    let str_names : (string, unit) Hashtbl.t = Hashtbl.create 4 in
    let uses_string = ref false in
    (* `s != "" -> len(s) > 0`, as a GROUND implication per declared string
       constant rather than a quantified axiom.

       The `Str` sort is uninterpreted and `$strlen` is constrained only by
       non-negativity, so knowing a value is distinct from the empty literal
       said nothing about its length: `if s == "" do … else <needs len(s) > 0>`
       skipped in the else-branch, the one string limitation the docs call out
       by name.  The missing fact is true of byte length — the empty string is
       the only string of length 0 — and stating it needs no string theory.

       Ground, not `forall`: the fact is only ever needed about constants this
       VC already declares, and a quantified axiom is what turned every
       stdlib Array bounds check into a 1.5 s `unknown` once before (see
       [Refine_encode.build_measure_preamble]'s note).  Registered from BOTH
       sides because the empty literal and the variable can be minted in
       either order. *)
    let pin_nonempty_len (c : string) (empty_c : string) =
      if c <> empty_c then
        push_structural
          (Smt.Implies
             ( Smt.Ne (Smt.Const c, Smt.Const empty_c)
             , Smt.Gt (Smt.App (strlen_fn, [ Smt.Const c ]), Smt.IntLit 0) ))
    in
    let declare_str_const c =
      if not (Hashtbl.mem str_names c) then begin
        Hashtbl.replace str_names c ();
        uses_string := true;
        decls := (c, Smt.sdata str_sort) :: !decls;
        (* The empty literal may already have been minted. *)
        match Hashtbl.find_opt str_lit_tbl "" with
        | Some empty_c -> pin_nonempty_len c empty_c
        | None -> ()
      end
    in
    (* A string literal's constant, minted on first sight.  Literal text is NOT
       embedded in the symbol (arbitrary text is not a legal SMT-LIB symbol); an
       index is used instead.  Two facts are asserted: the pinned length, and
       distinctness from every literal already seen.

       LENGTH IS IN BYTES.  March's `string_length` builtin is `String.length`
       in the interpreter and an alias for `march_string_byte_length` in native
       codegen, so bytes is not a conservative guess, it is what that builtin
       means.  OCaml's [String.length] over the already-unescaped literal is
       exactly that.

       March DOES have a codepoint-length primitive — `String.codepoint_count`,
       which returns 1 for "é" where every byte-length spelling returns 2.  It
       is simply not what `$strlen` denotes, and must never be aliased to it;
       see [measure_alias].  (An earlier revision of this comment claimed the
       language had no such primitive.  It does, and reasoning from that claim
       is how a codepoint count nearly got equated with a byte count.) *)
    let str_lit_const (s : string) : Smt.term option =
      if not (string_len_available ()) then None
      else
        match Hashtbl.find_opt str_lit_tbl s with
        | Some c -> Some (Smt.Const c)
        | None ->
          let c = Printf.sprintf "$str%d" (Hashtbl.length str_lit_tbl) in
          Hashtbl.replace str_lit_tbl s c;
          declare_str_const c;
          push_structural
            (Smt.Eq (Smt.App (strlen_fn, [ Smt.Const c ]), Smt.IntLit (String.length s)));
          Hashtbl.iter
            (fun s' c' ->
              if s' <> s then push_structural (Smt.Ne (Smt.Const c, Smt.Const c')))
            str_lit_tbl;
          (* Stage 2: the same literal in a reflected body (D9). *)
          if !Reflect_state.arm_on then
            push_structural (Smt.Eq (Smt.Const c, Smt.App (Reflect_state.str_lit_sym s, [])));
          (* ...and the mirror of [declare_str_const]'s registration: if THIS
             is the empty literal, every string constant already declared
             gains its `!= "" -> len > 0` implication. *)
          if s = "" then
            Hashtbl.iter (fun c' () -> pin_nonempty_len c' c) str_names;
          Some (Smt.Const c)
    in
    (* Reflect a STRING-typed actual.  Side effects (declarations, assumptions)
       must happen once per key, hence the memo table.  A refined string local
       carries its own predicate in as an assumption — that is what makes
       `fn f(s : {String | len(_) > 0}) … nonempty(s)` provable rather than
       merely unprovable-and-skipped. *)
    let str_reflected : (string, Smt.term option) Hashtbl.t = Hashtbl.create 4 in
    let reflect_str (key : string) (e : A.expr) : Smt.term option =
      match Hashtbl.find_opt str_reflected key with
      | Some cached -> cached
      | None ->
        let result =
          if not (string_len_available ()) then None
          else
            match e with
            | A.ELit (A.LitString s, _) -> str_lit_const s
            | A.EVar { A.txt = x; _ } ->
              declare_str_const x;
              let xc = Smt.Const x in
              (match List.assoc_opt x sc with
               | Some (b, q, Some srt) when srt = str_sort ->
                 let rv n = if n = b || n = "_" then Some xc else None in
                 let rm m n =
                   if m = "len" && (n = b || n = "_") then Some (Smt.App (strlen_fn, [ xc ]))
                   else None
                 in
                 (match smt_of ~resolve_var:rv ~resolve_measure:rm
                          ~resolve_str_lit:str_lit_const q with
                  | Some qa -> push_user qa
                  | None -> ())
               | _ -> ());
              Some xc
            (* Any other string-producing expression (a concatenation, a call)
               is opaque to this encoding — skip rather than guess. *)
            | _ -> None
        in
        Hashtbl.replace str_reflected key result;
        result
    in
    let absorb = function
      | Some (t, d, a) -> decls := d @ !decls; push_user_list a; Some t
      | None -> None
    in
    (* `a.rem` appearing as an ACTUAL argument.  Deliberately the same
       construction [path_resolve_field] uses below for `a.rem` in a PATH
       CONDITION — the record's SMT selector applied to `Const a` — because the
       guard and the goal only meet if both sides land on the identical term.
       The declaration is RETURNED (via [reflect_scalar]'s decls channel and
       [absorb]) rather than pushed straight onto [decls], so a field read that
       never makes it into the goal contributes no stray declaration.
       A receiver outside [recenv] (no known record sort) stays None: the
       obligation is skipped exactly as before, never guessed. *)
    let arg_resolve_field varname fname =
      match List.assoc_opt varname re with
      | None -> None
      | Some sort_name ->
        (match make_field_resolver varname sort_name (Smt.Const varname)
                 varname fname with
         | None -> None
         | Some t ->
           if not (List.mem sort_name !adt_sorts) then
             adt_sorts := sort_name :: !adt_sorts;
           Some (t, [ (varname, adt_sort sort_name) ]))
    in
    (* Reflection must be stable per binder within one [check_call]: two
       syntactic occurrences of the same binder (or the same cross-argument
       parameter name) in a predicate denote the same value, so they must
       resolve to the same SMT constant.  [reflect_scalar]'s call-argument
       branch mints a *fresh* constant on every invocation (via [ret_ctr]),
       so without memoizing here a predicate like [_ != 4] combined with
       [n > 3 && n < 5] would bind each `_`/`n` occurrence to a different
       constant and lose the contradiction between them.  Caching the
       reflection (not just its absorption) fixes that; re-[absorb]ing an
       identical reflection is harmless (decls are deduplicated before the
       VC is built, and a repeated assumption is the same term). *)
    let reflect_cache
      : (string, (Smt.term * (string * Smt.sort) list * Smt.term list) option) Hashtbl.t =
      Hashtbl.create 8
    in
    let reflect_cached key compute =
      match Hashtbl.find_opt reflect_cache key with
      | Some cached -> cached
      | None ->
        let result = compute () in
        Hashtbl.add reflect_cache key result;
        result
    in
    (* ── The record-refined-parameter path ──────────────────────────────────
       A record actual is NOT a scalar: it must become a datatype term so the
       predicate's `v.field` projections select from it.  We recognise exactly
       two shapes and SKIP everything else:

         - a record literal `{ port: 0 }`  -> the constructor applied to its
           field terms, reordered into declaration order.  If ANY field is
           itself unreflectable — or reflects to a term that would not be
           WELL-SORTED at that field's declared sort — the whole record
           reflects to None: a partial or ill-sorted reflection would either
           assert facts about fields we cannot see, or build a VC z3 answers
           with an `(error …)`.
         - a variable holding a record-refined local/param -> an opaque
           datatype constant carrying that local's own predicate as an
           assumption, which is what lets a refinement forward through a call.

       An unrefined record variable, a call, a field access, … all yield None
       and the call is skipped — the definite-failure stance.

       Note this path deliberately keeps the SAME two-discharge decision
       procedure as the Int path (report only when ¬goal is Verified).  It does
       NOT use check_post's report-on-SAT branch, so a record fact that merely
       fails to establish the callee's precondition stays silent. *)
    let scalar_arg e = absorb (reflect_scalar ~postcond sc e) in
    (* A stand-in for a record field we cannot reflect (see
       [reflect_record_literal]).  Fresh per occurrence, declared at the field's
       DECLARED sort, and given NO assumption — so it denotes an arbitrary value
       and the call-site's "report only when ¬goal is Verified" rule can never
       conclude anything from it.  Its only job is to keep the VC well-sorted so
       the record's CHECKABLE fields survive a sibling we cannot see. *)
    let opaque_ctr = ref 0 in
    let opaque_field (s : Smt.sort) : Smt.term =
      incr opaque_ctr;
      let nm = Printf.sprintf "fld$op%d" !opaque_ctr in
      decls := (nm, s) :: !decls;
      Smt.Const nm
    in
    let rec record_term sort_name (actual : A.expr) : Smt.term option =
      match actual with
      | A.ERecord (fields, _) ->
        reflect_record_literal ~opaque:opaque_field sort_name fields (fun sort e ->
          match scalar_arg e with Some t when term_fits_sort sort t -> Some t | _ -> None)
      | A.EVar { A.txt = x; _ } ->
        (match List.assoc_opt x sc with
         | Some (b, q, Some s) when s = sort_name ->
           let c = Smt.Const x in
           decls := (x, adt_sort sort_name) :: !decls;
           (* The carried predicate must resolve `b.field` against the SAME
              term the goal projects from, or the assumption constrains a
              different value than the one being checked. *)
           let rv n = if n = b || n = "_" then Some c else None in
           let rf = make_field_resolver b sort_name c in
           (match smt_of ~resolve_var:rv ~resolve_measure:(fun _ _ -> None)
                    ~resolve_field:rf q with
            | Some qa -> push_user qa
            (* Untranslatable predicate: the constant stays unconstrained, so
               neither the goal nor its negation can be proven and the call is
               skipped.  Sound, just weaker. *)
            | None -> ());
           Some c
         (* An UNREFINED record variable of the right type ([recenv]).  It
            reflects to an opaque constant carrying NO predicate: on its own
            that proves nothing in either direction, so the call is still
            skipped unless the PATH context — a `if c.port >= 1` guard,
            reflected onto this very constant by [path_resolve_field] — settles
            it.  Before this the whole call was skipped, so a guarded call could
            never discharge and a guard that made the call a DEFINITE failure
            was never reported. *)
         | _ ->
           (match List.assoc_opt x re with
            | Some s when s = sort_name ->
              decls := (x, adt_sort sort_name) :: !decls;
              Some (Smt.Const x)
            | _ -> None))
      (* A direct CALL returning a record, whose callee has a PROVEN
         postcondition at this very record sort.  Records are a subset of the
         ADT sorts, so the Int postcondition path ([reflect_scalar]) and the
         variant path ([reflect_dt]) both already carried their return
         refinements to call sites; only the record shape was dropped here, so
         `needLow(mk())` was silently skipped while the identically-shaped Int
         version was caught.

         The result becomes a FRESH constant — never a name borrowed from the
         caller, so it cannot collide with a symbol declared at another sort —
         carrying the instantiated postcondition as an assumption.

         Two guards keep this from guessing.  The sort equality test: a
         postcondition about some OTHER record says nothing about this one and
         asserting it here would be ill-sorted.  And [gate_unverified_posts]
         has already cleared [ret] on every signature whose postcondition the
         DEFINITION side did not prove, so anything [postcond] returns is a
         fact rather than a trusted contract. *)
      (* Reflection stage 2: a reflected call returning this record is its
         logic symbol over its arguments, a record argument through this same
         function and a scalar one through [reflect_scalar]; any other
         argument declines.  Stage 1 only notes the frontier. *)
      | A.EApp (A.EVar _, (_ :: _ as cargs), csp) when Reflect_state.stage2_call_at ~args:cargs csp -> (
        let sym = Option.get (Reflect_state.resolve_site csp) in
        match Reflect_state.sig_of sym with
        | Some fs when fs.Reflect_state.fs_ret = adt_sort sort_name ->
          let cargs = Reflect_state.args_at csp cargs in
          if List.length cargs <> List.length fs.Reflect_state.fs_params then None
          else
            let parts =
              List.map2
                (fun a p ->
                  match p with
                  | Smt.SData (n, []) when is_record_sort n ->
                    let t = record_term n a in
                    if t <> None && not (List.mem n !adt_sorts) then adt_sorts := n :: !adt_sorts;
                    t
                  | (Smt.SInt | Smt.SBool | Smt.SFloat) as sort -> absorb (reflect_scalar ~postcond ~sort sc a)
                  | _ -> None)
                cargs fs.Reflect_state.fs_params
            in
            if List.exists Option.is_none parts then None
            else Some (Smt.App (sym, List.map Option.get parts))
        | _ -> None)
      | A.EApp (A.EVar { A.txt = fname; _ }, cargs, _) -> (
        match postcond fname cargs with
        | Some (b, q, Some srt) when srt = sort_name ->
          incr ret_ctr;
          let nm = Printf.sprintf "%s$rec%d" fname !ret_ctr in
          let c = Smt.Const nm in
          decls := (nm, adt_sort sort_name) :: !decls;
          (* [q] is already in the CALLER's namespace ([postcond_of] substituted
             the actuals).  Its binder — and its `b.field` projections — must
             resolve against the SAME term the goal projects from. *)
          let rv n = if n = b || n = "_" then Some c else None in
          let rf = make_field_resolver b sort_name c in
          (match smt_of ~resolve_var:rv ~resolve_measure:(fun _ _ -> None)
                   ~resolve_field:rf q with
           | Some qa -> push_user qa
           (* Untranslatable predicate: the constant stays unconstrained, so
              neither the goal nor its negation is provable and the call is
              simply skipped. *)
           | None -> ());
          Some c
        | _ -> None)
      | _ -> None
    in
    let record_self sort_name = record_term sort_name self_actual in
    (* The record sort a callee parameter OTHER than the refined one is declared
       at, and the term for its actual (memoized: one actual, one term). *)
    let callee_record_sort name =
      match Option.bind (List.assoc_opt name name_pos) (fun i -> List.nth_opt sg.param_tys i) with
      | Some ty -> record_sort_of_param_ty ty
      | None -> None
    in
    let callee_record_terms : (string, Smt.term option) Hashtbl.t = Hashtbl.create 4 in
    let callee_record_term name =
      match Hashtbl.find_opt callee_record_terms name with
      | Some t -> t
      | None ->
        let t =
          match callee_record_sort name, actual_of_name name with
          | Some s, Some a ->
            let t = record_term s a in
            if t <> None && not (List.mem s !adt_sorts) then adt_sorts := s :: !adt_sorts;
            t
          | _ -> None
        in
        Hashtbl.replace callee_record_terms name t;
        t
    in
    (* [`Other] = every non-record subject — Int, String and variant ADT — each
       handled by its own resolver below, unchanged.
       [`Skip]   = a RECORD parameter whose actual we cannot reflect; the goal
                   is not even built, so the call is silently skipped. *)
    let mode =
      match rp.sort with
      | Some sort_name when is_record_sort sort_name ->
        (match record_self sort_name with
         | None -> `Skip
         | Some t ->
           (* Seed the ADT preamble so this VC gets the record's
              `declare-datatypes`.  Sharing main's [adt_sorts] machinery (rather
              than emitting a separate record preamble) is what keeps a VC that
              mentions a record AND a tester AND a string free of duplicate sort
              declarations, which z3 rejects inside one push. *)
           if not (List.mem sort_name !adt_sorts) then adt_sorts := sort_name :: !adt_sorts;
           `Record (sort_name, t))
      | _ -> `Other
    in
    (* Resolve a scalar variable IN THE PREDICATE, i.e. in the CALLEE's
       namespace: the refined binder (`_` or its declared name) denotes this
       call's actual argument, and another parameter's name denotes that
       parameter's actual.  Path conditions live in the CALLER's namespace and
       must NOT come through here — see [path_resolve_var]. *)
    let is_self name = name = rp.binder || name = "_" in
    (* The SMT symbol standing for the refined value in MEASURE position.
       Both spellings of the binder — the anonymous `_` of `{Tree | size(_) < 0}`
       and the named `v` of `{v : Tree | size(v) < 0}` — denote the same value,
       so both must reflect to one canonical symbol.  Emitting the binder's
       source name instead was wrong twice over:

         - `_` is a RESERVED SMT-LIB token (it heads indexed identifiers such
           as `(_ is Ctor)`), so `(declare-const _ M_Tree)` made z3 answer
           `(error …)`.  The predicate was therefore never decided — and `_` is
           the DOCUMENTED idiom, so the spelling the docs teach silently
           checked nothing while the named spelling worked.  Worse, a malformed
           VC on the shared `z3 -in` channel is not merely a missed check.
         - a named binder that collides with a caller-scope Int variable would
           put one symbol at two sorts, the same hazard [is_recvar] guards.

       `$self` cannot collide with a March identifier. *)
    (* The Int symbol standing for `m(x)` where [x] is a March NAME — the one
       channel through which a non-axiomatised measure over a variable is
       reflected, on the goal side and (via [load_scope_measure_facts] below) on
       the assumption side.  Memoized per `(m, x)` so BOTH sides name the symbol
       exactly once: z3 rejects a duplicate `declare-const` as a hard error, and
       a malformed VC comes back `Unknown`, i.e. an ordinary-looking SKIP with no
       signal that anything went wrong.  (This VC builder does deduplicate
       [decls] by (name, sort) pair before rendering, so an identical second
       declaration would in fact have survived; the memo does not rely on that,
       and it additionally keeps the `>= 0` assumption from being asserted
       twice.) *)
    let measure_var_cache : (string, Smt.term option) Hashtbl.t = Hashtbl.create 8 in
    let quantified_element = function Smt.SInt | Smt.SBool -> true | _ -> false in
    let quantified_set_sort m x =
      match caller_sort_of x with
      | Some (Smt.SData (adt, element :: _))
        when (m = "keys" && adt = adt_sort_name ~arity:2 "Map")
          || (m = elts_measure && (adt = list_adt || adt = adt_sort_name ~arity:1 "Set")) ->
        if quantified_element element then Some element else None
      | _ -> None in
    let measure_of_var m x =
      if quantified && x = "_" then None else
      if quantified && is_builtin_set_measure m && quantified_set_sort m x = None then None else
      if quantified && m = "len" && caller_dt x = Some list_adt
         && quantified_set_sort elts_measure x = None then None else
      if quantified && (m = "len" || m = elts_measure) && caller_dt x = Some list_adt then begin
        let sort = Option.value (caller_sort_of x) ~default:(adt_sort list_adt) in
        decls := (x, sort) :: !decls;
        Some (Smt.App ((if m = "len" then list_len_measure else list_elts_measure), [Smt.Const x]))
      end else
      let nm = m ^ "$" ^ x in
      match Hashtbl.find_opt measure_var_cache nm with
      | Some cached -> cached
      | None ->
        let c = Smt.Const nm in
        (* `elts(x)` is a SET constant at the placeholder element sort
           ([resolve_set_sorts] settles it per VC); every other measure is
           an Int. *)
        if is_builtin_set_measure m || is_set_measure m then
          decls := (nm, Smt.SSet (if quantified && is_builtin_set_measure m then
            Option.get (quantified_set_sort m x) else Smt.set_unknown_elem)) :: !decls
        else decls := (nm, Smt.SInt) :: !decls;
        (* `len` is known non-negative; user measures get no axiom in v1 (sound;
           guarded uses still discharge via the path context). *)
        if is_nonneg_measure m then push_structural (Smt.Ge (c, Smt.IntLit 0));
        let r = Some c in
        Hashtbl.replace measure_var_cache nm r;
        r
    in
    (* ── Caller-namespace resolvers for a caller-scope refinement's OWN
       predicate ─────────────────────────────────────────────────────────────
       Passed to [reflect_scalar] so a promise mentioning a sibling parameter
       survives instead of being discarded whole (see its header).  The name is
       a CALLER variable and denotes ITSELF, exactly as [path_resolve_var]
       treats a name in a path condition — the same discipline, and for the same
       reason: routing it through the goal-side resolvers would silently
       re-point it at a callee actual whenever the two happen to share an
       identifier.

       The two sort guards are not optional.  A `Str`-sorted or record-sorted
       name re-declared here at `Int` puts one symbol at two sorts, which makes
       z3 emit an error line — and a malformed VC on the shared `z3 -in` channel
       desynchronises it and silently switches refinement checking off for the
       rest of the compilation.  Returning [None] instead drops the sub-term and
       with it the fact, which only loses a proof. *)
    (* Forward cell for [load_scalar_name_fact] (defined below, it needs the
       path resolvers): a caller name a caller-namespace fact mentions carries
       its OWN scope fact too.  `need_pos(inc(n))` lends `inc`'s `_ > x` as
       `inc$ret > n`, and without `n >= 0` beside it that fact connected to
       nothing (G1, demand chains 2026-10-24).  A scope fact is a hypothesis
       of this point of the walk, so loading one more is sound; the table
       inside the loader stops a cycle of facts naming each other. *)
    let load_name_fact_ref : (string -> unit) ref = ref (fun _ -> ()) in
    let foreign_var name =
      if quantified && name = "_" then None else begin
      !load_name_fact_ref name;
      if Hashtbl.mem str_names name then None
      (* A caller `String` (design B3): pinned into the `Str` sort like any
         other string name, so every later producer agrees, and dropped here
         exactly as a known string name is. *)
      else if caller_is_str name then (ignore (reflect_str ("$caller$" ^ name) (A.EVar { A.txt = name; A.span })); None)
      else if is_recvar name then None
      else
        match caller_dt name with
        (* A caller datatype value denotes itself at its datatype sort, the
           declaration [reflect_dt]'s `EVar` arm gives the same name. *)
        | Some adt ->
          if not (List.mem adt !adt_sorts) then adt_sorts := adt :: !adt_sorts;
          Some (Smt.Const name, (name, adt_sort adt))
        | None -> Some (Smt.Const name, (name, caller_scalar_of name))
      end
    in
    (* Route measures through the SAME memo the goal side uses, so a promise
       about `len(xs)` and a goal about `len(xs)` land on the one `len$xs`
       symbol.  Two independently-declared constants would be two unrelated
       integers and the fact would connect to nothing — a skip that looks
       exactly like a proof from outside. *)
    let foreign_measure m name = measure_of_var m name in
    (* ── `elts` over a LITERAL list or a CALL actual ────────────────────────
       A literal reflects to the concrete set of its heads: an Int literal,
       a string literal (minted like any other), or a caller variable at its
       caller sort — any other head (a nested constructor, a call) makes the
       whole list opaque.  A call whose callee has a PROVEN (or assumed)
       postcondition about `elts(_)` becomes a fresh set constant carrying
       that postcondition, the set analogue of [reflect_scalar]'s call
       branch: `need(mk())` then discharges from `mk`'s own contract. *)
    (* Forward cell for [load_scope_measure_facts] (defined below), which
       itself resolves nested calls through [set_of_call]. *)
    let load_scope_measure_facts_ref : (string -> unit) ref = ref (fun _ -> ()) in
    (* Measures a call result can carry through its callee's postcondition:
       the built-in set measures, and the built-in `len` when no user measure
       took that name. *)
    let is_call_measure (m : string) : bool =
      is_builtin_set_measure m || (m = "len" && not (is_axiom_measure "len"))
    in
    let reflect_set_head (a : A.expr) : Smt.term option =
      match a with
      | A.ELit (A.LitInt n, _) -> Some (Smt.IntLit n)
      | A.ELit (A.LitString str, _) -> str_lit_const str
      | A.EVar { A.txt = x; _ } ->
        if Hashtbl.mem str_names x then Some (Smt.Const x)
        (* A caller `String` element is a `Str` constant carrying its own
           scope refinement, as a `String` actual is ([reflect_str]); the key
           is caller-namespaced so it never meets a callee parameter's. *)
        else if caller_is_str x then reflect_str ("$caller$" ^ x) a
        else if is_recvar x then None
        else begin
          decls := (x, caller_scalar_of x) :: !decls;
          Some (Smt.Const x)
        end
      | _ -> None
    in
    let rec reflect_list_literal (a : A.expr) : Smt.term option =
      match a with
      | A.ECon ({ A.txt = "Nil"; _ }, [], _) -> Some (Smt.SetEmpty Smt.set_unknown_elem)
      | A.ECon ({ A.txt = "Cons"; _ }, [ h; tl ], _) ->
        (match reflect_set_head h, reflect_list_tail tl with
         | Some ht, Some rest -> Some (Smt.SetUnion (Smt.SetSng (Smt.set_unknown_elem, ht), rest))
         | _ -> None)
      | _ -> None
    (* The tail of a constructor chain may be a NAME (`Cons(h, acc)` in an
       accumulator call, plan step 2.5): its elements are that name's own
       `elts$acc` constant, carrying whatever the caller's scope promises. *)
    and reflect_list_tail (tl : A.expr) : Smt.term option =
      match tl with
      | A.EVar { A.txt = x; _ } when not (is_recvar x) && not (Hashtbl.mem str_names x) ->
        !load_scope_measure_facts_ref x;
        measure_of_var elts_measure x
      | _ -> reflect_list_literal tl
    in
    (* [load_scope_measure_facts] is defined below and itself resolves nested
       calls through [elts_of_call]; a forward cell breaks the cycle.  A
       measure over a caller NAME inside a substituted contract must load
       that name's own promise first, or `let s = from_list([1,2])` followed
       by `to_list(s)` connects `elts$s` to nothing. *)
    let rec set_of_call (m0 : string) (fname : string) (cargs : A.expr list) : Smt.term option =
      match postcond fname cargs with
      | None -> None
      | Some (b, q, _) ->
        incr ret_ctr;
        (* `elts`/`keys` of the call is a set; the built-in `len` of it (plan
           step 2.2: a list contract proved by induction reaches the call site
           through here) is a non-negative Int. *)
        let is_len = m0 = "len" in
        let nm = Printf.sprintf "%s$%s%d" fname (if is_len then "len" else "set") !ret_ctr in
        let c = Smt.Const nm in
        if is_len then begin
          decls := (nm, Smt.SInt) :: !decls;
          push_structural (Smt.Ge (c, Smt.IntLit 0))
        end
        else decls := (nm, Smt.SSet Smt.set_unknown_elem) :: !decls;
        (* [q] is already in the CALLER's namespace.  Its binder's `elts` is
           this constant; a measure over any other name is that caller name's
           own memoized symbol, under the same sort guards the scope-fact
           loader applies; a bare caller variable (`singleton(x)`) reflects
           through [foreign_var]; a measure over a NESTED call
           (`elts(Set.empty())` after substitution) recurses. *)
        let rv n =
          if n = b || n = "_" then None
          else match foreign_var n with Some (t, d) -> decls := d :: !decls; Some t | None -> None
        in
        let rm m n =
          (* The binder's OWN measure (`elts(_)` for an `elts` request,
             `keys(_)` for a `keys` request) is this constant; a contract
             phrased in a different measure says nothing about it. *)
          if n = b || n = "_" then (if m = m0 then Some c else None)
          else if Hashtbl.mem str_names n || is_recvar n || caller_scalar_of n <> Smt.SInt then None
          else if is_axiom_measure m then None
          else begin
            !load_scope_measure_facts_ref n;
            measure_of_var m n
          end
        in
        let rmc m f cargs' = if is_call_measure m then set_of_call m f cargs' else None in
        (* Conjunct by conjunct (gap L3).  [rm] answers only the REQUESTED
           measure of the binder, so a `len` request against `elts(_) ==
           elts(xs) && len(_) == len(xs)` cannot translate the `elts` half,
           and translating the conjunction whole dropped the `len` half with
           it: the callee proved both, the caller got neither.  Every
           conjunct of a proved (or assumed) postcondition holds on its own,
           so each one that translates is an assumption; one that does not is
           dropped alone.  (A conjunct reflected alone carries its own
           division definedness side condition — [smt_of]'s `defined(p) && p`
           — which held, since the whole conjunction evaluated to `true`.) *)
        List.iter
          (fun qc ->
            match smt_of ~resolve_var:rv ~resolve_measure:rm ~resolve_str_lit:str_lit_const
                    ~resolve_measure_call:rmc qc with
            | Some qa -> push_user qa
            | None -> ())
          (conjuncts_of q);
        Some c
    in
    (* Whether [set_of_call] would find a contract: a call whose callee has
       none keeps the fallback below (a fresh non-negative length), so the
       skip it produces stays the same undecided one it always was. *)
    let set_of_call_available fname cargs = postcond fname cargs <> None in
    (* The list length of a CALLER list expression: a Cons/Nil chain whose
       innermost tail is `Nil`, a caller NAME (its scope facts loaded first,
       as for a bare-name actual), or a call with a proved `len` post —
       `k + len$t`.  [None] for anything else.  Used for a `Cons` actual
       (gap L2) and for the argument of `List.length(e)` in actual position
       (gap L4, [reflect_scalar]'s `List.length` arm). *)
    let rec cons_len_term (a : A.expr) : Smt.term option =
      match a with
      | A.ECon ({ A.txt = "Nil"; _ }, [], _) -> Some (Smt.IntLit 0)
      | A.ECon ({ A.txt = "Cons"; _ }, [ _; tl ], _) ->
        Option.map (fun t -> Smt.Add (t, Smt.IntLit 1)) (cons_len_term tl)
      | A.EVar { A.txt = x; _ } when (not (is_recvar x)) && not (Hashtbl.mem str_names x) ->
        !load_scope_measure_facts_ref x;
        measure_of_var "len" x
      | A.EApp (A.EVar { A.txt = fname; _ }, cargs, _) when set_of_call_available fname cargs ->
        set_of_call "len" fname cargs
      | _ -> None
    in
    (* `List.length(e)`'s argument [e] is a CALLER expression, so its length
       is [cons_len_term]'s, never the callee-side resolution — a caller `xs`
       is `len$xs` even when the callee also has a parameter `xs`.  Only
       sound for `len` while the builtin `len` means list length. *)
    let foreign_len (a : A.expr) : Smt.term option =
      if is_call_measure "len" then cons_len_term a else None
    in
    (* A measure over a nested call inside a scalar callee's contract. *)
    let rmc_scalar m f cargs = if is_call_measure m then set_of_call m f cargs else None in
    let self_dt_sym = "$self" in
    let self_is_str = rp_is_str rp in
    (* The SMT symbol the subject ("_"/[rp.binder]) actually reflects to in
       THIS goal — populated by [mark_self] wherever [resolve_var] or
       [resolve_measure] resolves a self reference to a term with a stable
       top-level symbol (a bare [Const], or a single-arg [App] wrapping one,
       e.g. the `$strlen` wrapper).  Deliberately NOT the source argument's
       own spelling: a measure-typed subject (`len(_) > 0`) reflects to
       `Const "len$x"`, never `Const "x"` (see [measure_of_var]) — the
       UNCONSTRAINED CHECK has to compare against this, or it cannot work at
       all (it would search the assumptions for a symbol the goal itself
       never uses, and call a genuinely-guarded subject "unconstrained").

       [self_source_name] is the OTHER half, for the MESSAGE rather than the
       check: what the user actually typed, e.g. `"ys"`.  These are
       deliberately two different strings carried separately — printing
       [self_symbol] in `reason_detail` leaked `len$ys` into user-facing
       text (round 3 of this task's review): a symbol that appears nowhere
       in the user's program, which sends them looking for something that
       does not exist.  [self_source_name] is computed once, statically,
       from [self_actual] — not tracked dynamically like [self_symbol],
       because the source spelling does not depend on which reflection
       branch fired, only on whether the actual is a bare variable at all;
       an actual that is not (a call, a field access, a literal) has no
       single name to show the user, so this stays [None] and
       [Undecided.diagnose] must not report [Unconstrained_subject] without
       one — see its own comment. *)
    let self_symbol : string option ref = ref None in
    let self_source_name : string option =
      match self_actual with A.EVar { A.txt = x; _ } -> Some x | _ -> None
    in
    let mark_self (name : string) (t : Smt.term option) : Smt.term option =
      if is_self name then
        (match t with
         | Some (Smt.Const c) -> self_symbol := Some c
         | Some (Smt.App (_, [ Smt.Const c ])) -> self_symbol := Some c
         | _ -> ());
      t
    in
    (* A proved list-valued call carries a quantified contract as one typed
       value. Its indexing and length reads must share this constant; reducing
       the recursive function's body instead loses its induction theorem. *)
    let list_contract = function
      | A.EApp (A.EVar {A.txt = f; _}, args, _) ->
        (let result = postcond f args in
         match result with
         | Some (b, q, Some marker) when marker = list_adt || marker = meas_sort_prefix ^ list_adt -> Some (b, q)
         | _ -> None)
      | _ -> None in
    let reflect_actual sort actual =
      match quantified, sort, (if quantified then list_contract actual else None) with
      | true, Smt.SData (adt, args), _ when adt = list_adt
          && (match args with [elem] -> not (quantified_element elem) | _ -> true) -> None
      | true, Smt.SData (adt, _), Some (b, q) when adt = list_adt ->
        incr ret_ctr;
        let nm = Printf.sprintf "$quant_result%d" !ret_ctr in
        let value = Smt.Const nm in
        let extra = ref [] in
        let rv n =
          if n = b || n = "_" then Some value
          else Option.map (fun (t, d) -> extra := d :: !extra; t) (foreign_var n) in
        let rm m n =
          if n = b || n = "_" then
            if m = "len" then Some (Smt.App (list_len_measure, [value]))
            else if m = elts_measure then Some (Smt.App (list_elts_measure, [value]))
            else None
          else foreign_measure m n in
        let facts = match smt_of ~resolve_var:rv ~resolve_measure:rm q with Some t -> [t] | None -> [] in
        Some (value, (nm, sort) :: !extra, facts)
      | _ -> reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call:rmc_scalar
          ~foreign_field:arg_resolve_field ~foreign_len ~foreign_str_lit:str_lit_const ~sort sc actual in
    let resolve_var name =
      if quantified then
        (match (if is_self name then Some self_actual else actual_of_name name) with
         | Some (A.EVar {A.txt = x; _}) -> !load_scope_measure_facts_ref x
         | _ -> ());
      (* A String-typed subject reflects into the `Str` sort, never `Int`.  The
         choice is driven by a DECLARED type (the refinement's own base type for
         the binder, the callee's parameter type otherwise), never inferred from
         the actual — so an unknown stays unknown instead of being guessed. *)
      match mode with
      (* The refined value is a record: it stands for the datatype term, not
         for anything [reflect_scalar] could produce.  Records and strings are
         disjoint sorts, so this cannot shadow the String path. *)
      | `Record (_, t) when is_self name -> mark_self name (Some t)
      | _ ->
      if is_self name && self_is_str then
        mark_self name (reflect_str "$self" self_actual)
      else if (not (is_self name)) && name_is_str name then
        (match actual_of_name name with Some a -> reflect_str name a | None -> None)
      else if is_self name then
        (* Stage 2: a refined value of datatype type is its datatype sort, as
           the named spelling below already is, so `okz(_)` meets a reflected
           call over the actual exactly as `okz(g)` does (todo
           2026-11-04-lemma-hypothesis-reflected-call-not-assumed). *)
        (* A tuple has no scalar reading at all (S3 tuples): its datatype
           sort in both stages, or a path fact over it (`if p == q`) declares
           the same name at `$Tup2` beside the stage-1 `Int`. *)
        let sort =
          match List.nth_opt sg.param_tys rp.idx with
          | Some (Some ty) -> (
            match instance_sort_of_ty ty with
            | Smt.SData (n, _) as s when n <> "Elem" && (!Reflect_state.arm_on || quantified || is_tuple_adt n) -> s
            | _ -> self_scalar)
          | _ -> self_scalar
        in
        mark_self name
          (absorb
             (reflect_cached "$self" (fun () ->
                  reflect_actual sort self_actual)))
      else if callee_record_sort name <> None then callee_record_term name
      else
        match actual_of_name name with
        | Some a ->
          (* Reflection stage 2: a parameter of datatype type is its datatype
             sort, so it can meet a reflected call over the same value (the
             Int default below is what stage 1 has always used). *)
          let sort =
            match Option.bind (List.assoc_opt name name_pos) (fun i -> List.nth_opt sg.param_tys i) with
            | Some (Some ty) -> (
              match instance_sort_of_ty ty with
              | Smt.SData (n, _) as s when n <> "Elem" && (!Reflect_state.arm_on || quantified || is_tuple_adt n) -> s
              | _ -> scalar_of_name name)
            | _ -> scalar_of_name name
          in
          absorb
            (reflect_cached name (fun () ->
                 reflect_actual sort a))
        | None ->
          (* a caller-scope variable from the path context *)
          if Hashtbl.mem str_names name then Some (Smt.Const name)
          else if caller_is_str name then reflect_str ("$caller$" ^ name) (A.EVar { A.txt = name; A.span })
          (* …unless it is a caller-scope RECORD, which lives at a datatype sort.
             Declaring it `Int` here would put one symbol at two sorts; dropping
             the sub-term instead just loses a fact (silence). *)
          else if is_recvar name then begin
            (* …and is then that record's constant at its datatype sort, the
               one a field read projects from ([path_resolve_field]), so `p` in a lemma's
               theorem (`swp(swp(p)) == p`) and `p.x` meet on one symbol. *)
            let sort_name = List.assoc name re in
            decls := (name, adt_sort sort_name) :: !decls;
            if not (List.mem sort_name !adt_sorts) then adt_sorts := sort_name :: !adt_sorts;
            Some (Smt.Const name)
          end
          else begin
            (match caller_dt name with
             | Some adt ->
               if not (List.mem adt !adt_sorts) then adt_sorts := adt :: !adt_sorts;
               decls := (name, adt_sort adt) :: !decls
             | None -> decls := (name, caller_scalar_of name) :: !decls);
            Some (Smt.Const name)
          end
    in
    (* ── A caller-scope refined ADT parameter's own promise ──────────────────
       `fn outer(ys : {List(Int) | len(_) > 0}) … inner(ys)`: the goal for the
       inner call is `len$ys > 0`, and until this existed nothing said anything
       about `len$ys`, so the VC was satisfiable both ways and the call was
       SKIPPED — while the identically-shaped `Int` version composed, because
       [reflect_scalar]'s `EVar` arm consults [sc] for scalar sorts and there is
       no scalar sort for a list.

       So: when the actual is a bare name carrying a MEASURE-ONLY scope entry
       ([meas_sort_prefix]), reflect that entry's own predicate as an assumption.
       Three restrictions keep this from guessing:

         - the predicate's measures must apply to the entry's OWN refined value.
           That value has THREE spellings, all of which denote it and all of
           which must resolve identically: the anonymous `_`, the annotation's
           declared binder `v` (`{v : List(Int) | len(v) > 0}`), and the
           parameter's OWN name `ys` (`{List(Int) | len(ys) > 0}`).  A measure
           over any OTHER name is a different value; returning None there drops
           the whole predicate rather than mis-attributing it.

           Accepting only the first two (as this did until 2026-07-29) is the
           same spelling-class bug the GOAL side carried until 2026-07-27, in
           this same file: the third spelling silently composed nothing, so
           `fn outer(ys : {List(Int) | len(ys) > 0}) do inner(ys) end` stayed
           `1 proved, 1 skipped` while the other two spellings proved both
           calls.  A skip emits no diagnostic, so renaming a binder into the
           parameter's own name silently unwired composition.  All three
           spellings are now pinned by tests in BOTH directions (the positive
           case AND a weaker `len(ys) >= 0` control that must still skip).
         - the fact must be phrased over the SAME symbol the goal side uses for
           this value, which differs by measure class:
             · a NON-axiomatised measure (list `len`, a plain user measure) is a
               bare uninterpreted Int, `m$x`, via the memoized [measure_of_var];
             · an AXIOMATISED `@[measure]` ranges over the datatype itself, so
               the fact is `(m x)` with `x` declared at the measure's ADT sort —
               the same term the goal side builds when it reflects the actual
               `EVar x` through [reflect_dt].  That form only MEANS anything if
               the quantified-axiom preamble is attached to this VC, so it sets
               the very [uses_axiom] ref that gates it (defined once for the
               whole VC above; a second, disconnected flag would leave the
               assumption in the VC with nothing to interpret it).
         - [resolve_var] is `None` throughout: the binder denotes a LIST, not a
           scalar, so any predicate that mentions a variable OUTSIDE a measure
           is dropped entirely.  No approximation.  A measure over some other
           name IS translated — see [rm]'s non-self branch below — but only to
           the term the goal side builds for that same name.

       Sound direction: this only ADDS a hypothesis that the caller's own
       signature already promises about this very value, over the same symbol.
       It is loaded at most once per name per VC (the [done] table), so the
       assumption list cannot grow with the number of occurrences.

       Shadowing is handled upstream and not here: [scope_shadow] retires the
       name from [sc] at every binding construct, so after `let ys = tail(ys)`
       the lookup simply finds nothing and no fact is loaded.  Its SECOND
       trigger covers the relational case: an entry whose predicate MENTIONS a
       rebound name is retired too, so `let r = push(t, 5)` followed by a rebind
       of `t` drops `r`'s promise rather than re-reading `t` at its new value. *)
    let scope_facts_loaded : (string, unit) Hashtbl.t = Hashtbl.create 4 in
    let rec load_scope_measure_facts (x : string) : unit =
      if not (Hashtbl.mem scope_facts_loaded x) then begin
        Hashtbl.replace scope_facts_loaded x ();
        match List.assoc_opt x sc with
        | Some (b, q, Some s) when is_meas_sort s ->
          (* All three spellings of the refined value — `_`, the declared binder
             [b], and the scope entry's own name [x] — denote it.  See the note
             above; the goal side's [is_self]/[actual_of_name] pair already
             accepts the same three. *)
          let is_self_spelling n = n = b || n = "_" || n = x in
          (* The refined value itself is a LIST/SET, not a scalar: a bare self
             spelling reflects to nothing.  Any OTHER bare name is a caller
             variable (a relational contract's `singleton(x)` after
             substitution) and reflects through the caller's own resolver,
             the same way [rm] below treats a measure over a foreign name. *)
          let rv n =
            if is_self_spelling n then
              if quantified && caller_dt x = Some list_adt then begin
                let sort = Option.value (caller_sort_of x) ~default:(adt_sort list_adt) in
                decls := (x, sort) :: !decls;
                Some (Smt.Const x)
              end else None
            else match foreign_var n with Some (t, d) -> decls := d :: !decls; Some t | None -> None
          in
          (* ── A RELATIONAL carried predicate's OTHER names ───────────────────
             `fn push(t, x) : {Tree | size(_) == size(t) + 1}` stored against
             `let r = push(t, 5)` arrives here as `size(_) == size(t) + 1`,
             ALREADY in the caller's namespace ([postcond_of] substituted the
             actuals simultaneously, or abandoned propagation entirely).  So a
             non-self name denotes ITSELF, a caller-scope value — the same
             discipline [foreign_var]/[foreign_measure] apply to a refined
             parameter's own promise, and for the same reason: routing it
             through the GOAL-side resolvers would silently re-point it at a
             callee actual whenever a caller variable and a callee parameter
             happen to share a spelling.

             Refusing it outright (as this did until 2026-08-04) drops the
             sub-term, and [smt_of] then drops the WHOLE predicate: no
             assumption, VC satisfiable both ways, call silently skipped.  That
             is what made the motivating repro `needs_bigger(t, r)` report
             `1 proved, 1 skipped` with no diagnostic.

             What is emitted must be the term the GOAL side builds for the same
             name, or the fact connects to nothing and the skip merely looks
             like a proof:
               · axiomatised `@[measure]`: `(m n)` with `n` declared at the
                 measure's ADT sort — exactly what [reflect_dt]'s `EVar` arm
                 produces for this actual (goal side, [resolve_measure]), and
                 what its caller-scope fallback produces when the name is not a
                 callee parameter at all;
               · everything else: the memoized `m$n` from [measure_of_var],
                 which is literally the same call the goal side makes.
             A FRESH constant here would be the `{List(a) | len(_) > 0}` bug
             again — trivially satisfiable, hence a contract that enforces
             nothing while appearing to work.  The REJECT CONTROL test (a
             demand for a SMALLER tree, which `push` never provides) is what
             distinguishes the two.

             Shadowing needs nothing here: [scope_shadow] retires an entry both
             when its own name is rebound AND when its predicate MENTIONS a
             rebound name ([expr_mentions]), so a `t` rebound between the `let`
             and the call removes the whole entry rather than re-pointing this
             `Const t` at the new binding.  That second trigger already exists
             precisely because a promise may mention another name.

             Fail-closed: the sort guards (a `Str` name, a record name, a name
             already pinned to a non-Int scalar sort) drop the sub-term — and
             with it the whole fact — for a name this VC already knows at some
             other sort.  They are a cheap FIRST filter, not the invariant: what
             actually guarantees a one-symbol-two-sorts VC never reaches z3 (a
             single error line there desynchronises the shared `z3 -in` channel
             and silently switches refinement checking off for the rest of the
             compilation) is the [sort_conflict decls] gate further down, which
             sees the finished declaration list.  Losing a fact only loses a
             proof. *)
          let rm m' n =
            if not (is_self_spelling n) then
              if Hashtbl.mem str_names n || is_recvar n
                 || caller_scalar_of n <> Smt.SInt
              then None
              else if is_axiom_measure m' then begin
                let adt = Hashtbl.find axiom_measures m' in
                uses_axiom := true;
                decls := (n, adt_sort adt) :: !decls;
                Some (Smt.App (m', [ Smt.Const n ]))
              end
              else begin
                (* A promise phrased over ANOTHER let-bound name
                   (`let s2 = Set.insert(s1, 4, cmp)` carries
                   `elts(_) == union(elts(s1), …)`) connects to nothing
                   unless that name's own promise is loaded too — the same
                   step [set_of_call]'s [rm] takes.  Recursing here is what
                   makes a chain of any length transitive; the
                   [scope_facts_loaded] memo (set before the recursion)
                   makes it terminate on a cycle. *)
                load_scope_measure_facts n;
                measure_of_var m' n
              end
            else if is_axiom_measure m' then begin
              (* Gate the quantified-axiom preamble on the SHARED per-VC ref, so
                 `(m x)` here and `(m x)` in the goal are interpreted by the same
                 axioms.  Both this and the goal side declare `x` at the sort; the
                 VC builder deduplicates [decls] by (name, sort), and the
                 per-name [scope_facts_loaded] memo keeps a repeated occurrence
                 of the same name from re-loading the fact at all. *)
              let adt = Hashtbl.find axiom_measures m' in
              uses_axiom := true;
              decls := (x, adt_sort adt) :: !decls;
              Some (Smt.App (m', [ Smt.Const x ]))
            end
            else measure_of_var m' x
          in
          (* `elts(Set.empty())` in a substituted contract: a measure over a
             nested call stands that call up with its own contract. *)
          let rmc m f cargs = if is_call_measure m then set_of_call m f cargs else None in
          (match smt_of ~resolve_var:rv ~resolve_measure:rm ~resolve_str_lit:str_lit_const
                   ~resolve_measure_call:rmc q with
           | Some qa ->
             push_user qa
           | None -> ())
        | _ -> ()
      end
    in
    load_scope_measure_facts_ref := load_scope_measure_facts;
    (* ── A caller-scope refined ADT parameter's own CONSTRUCTOR-TAG promise ───
       The tester analogue of [load_scope_measure_facts], and the same gap:

         fn inner(o : {Option(Int) | is_Some(_)}) : Int do 0 end
         fn outer(p : {Option(Int) | is_Some(_)}) : Int do inner(p) end

       The goal for `inner(p)` is `((_ is Some) p)`, and [reflect_dt]'s `EVar`
       arm declares `p` as a FRESH, UNCONSTRAINED datatype constant — so the VC
       was satisfiable both ways and the call was SKIPPED, silently, while the
       measure-shaped version of the very same composition proved.  `outer`'s
       own signature already promises exactly this tag about exactly this value,
       so the fact is available; nothing was consulting [sc] for it.

       What fires, and only this:

         - the actual is a bare name [x] carrying a MEASURE-ONLY scope entry
           ([meas_sort_prefix] — the marker [refined_scope_ty] gives every
           registered non-record ADT, `Option` included);
         - that entry's predicate is EXACTLY a bare tester application over the
           entry's OWN refined value — no conjunction, no negation, no other
           subject.  All THREE spellings of that value are accepted: the
           anonymous `_`, the annotation's declared binder [b], and the
           parameter's own name [x].  Missing one of the three is the spelling
           class that has shipped broken three times in this file (twice on the
           measure side, once on the goal side); a skip emits no diagnostic, so
           the omission is invisible until someone renames a binder;
         - the tester's constructor is the SAME constructor this goal tests, and
           belongs to the SAME datatype sort [adt].  A DIFFERENT constructor is
           deliberately not loaded: `is_None(_)` composing into a callee that
           wants `is_Some(_)` would be sound to assume (and would turn the call
           into a reported violation, since the two are exclusive), but it is a
           strictly wider claim than "the caller already promised the goal", and
           a missed report costs nothing here while a wrong one is the failure
           this subsystem exists to prevent.

       The fact is phrased over `Const x` at sort [adt] — the very term
       [reflect_dt]'s `EVar` arm builds for this actual on the GOAL side — so
       assumption and goal meet on one symbol.  Both sides also emit the same
       `(x, SData adt)` declaration; the VC builder deduplicates [decls] by
       (name, sort) before rendering, and the per-(name, ctor) memo below keeps
       a repeated occurrence from re-asserting the assumption.

       Sound direction: this only ADDS a hypothesis the caller's own signature
       already states about this very value.  Shadowing is handled upstream by
       [scope_shadow], which retires the name from [sc] at every binding
       construct, so after `let p = None` or a `match` arm binding `p` the
       lookup finds nothing and no fact is loaded. *)
    let tester_facts_loaded : (string, unit) Hashtbl.t = Hashtbl.create 4 in
    let load_scope_tester_facts (adt : string) (goal_ctor : string) (x : string) : unit =
      let key = x ^ "|" ^ adt ^ "|" ^ goal_ctor in
      if not (Hashtbl.mem tester_facts_loaded key) then begin
        Hashtbl.replace tester_facts_loaded key ();
        match List.assoc_opt x sc with
        (* The caller's DECLARED datatype must be the goal's (review round 1
           of 2026-11-02, I2): a tester read in another datatype names a
           different constructor. *)
        | Some (b, q, Some s) when is_meas_sort s && s = meas_sort_prefix ^ adt -> (
          match q with
          | A.EApp (A.EVar { A.txt = t; _ }, [ A.EVar { A.txt = n; _ } ], _)
            when n = b || n = "_" || n = x -> (
            match ctor_of_tester t with
            | Some ctor when ctor_of_adt adt ctor = Some goal_ctor ->
              decls := (x, adt_sort adt) :: !decls;
              if not (List.mem adt !adt_sorts) then adt_sorts := adt :: !adt_sorts;
              push_user (Smt.IsCtor (goal_ctor, Smt.Const x))
            | _ -> ())
          | _ -> ())
        | _ -> ()
      end
    in
    (* Reflect a value into the SMT datatype term an axiomatised measure ranges
       over: a constructor application becomes (ctor …) (so the recursion axioms
       fire); a variable becomes a fresh datatype constant. *)
    let dt_counter = ref 0 in
    (* The datatype instance a callee parameter's DECLARED type gives
       (`t : {Tree(Int) | …}` → [Int]), for the refined value and for another
       parameter named in the predicate.  [None]: no declared instance; the
       term takes the `Elem` instance and [resolve_sorts] may refine it. *)
    let param_instance_args (name : string) : Smt.sort list option =
      let idx = if is_self name then Some rp.idx else List.assoc_opt name name_pos in
      match Option.bind idx (fun i -> List.nth_opt sg.param_tys i) with
      | Some (Some ty) ->
        (match instance_sort_of_ty ty with Smt.SData (_, a) when a <> [] -> Some a | _ -> None)
      | _ -> None
    in
    (* [args]: the instance to reflect at.  A constructor's fields then have
       their instantiated sorts, so an `Int` payload of a `Tree(Int)` reflects
       as the integer it is instead of an opaque stand-in. *)
    let rec reflect_dt ?(args : Smt.sort list option) adt e =
      let inst = match args with Some a -> Smt.SData (adt, a) | None -> adt_sort adt in
      match e with
      | A.ECon (ctor, cargs, _) when ctor_of_adt adt ctor.A.txt <> None ->
        (* [adt]'s own constructor of that source name (2026-11-02). *)
        let k = Option.get (ctor_of_adt adt ctor.A.txt) in
        let sorts =
          match args with
          | Some a ->
            List.map (Smt.instantiate a) (try Hashtbl.find ctor_field_sorts_poly k with Not_found -> [])
          | None -> (try Hashtbl.find ctor_field_sorts k with Not_found -> [])
        in
        if List.length cargs <> List.length sorts then None
        else
          List.fold_right2
            (fun a s acc ->
              match reflect_field a s, acc with Some t, Some ts -> Some (t :: ts) | _ -> None)
            cargs sorts (Some [])
          |> Option.map (fun ts -> Smt.Ctor (k, inst, ts))
      | A.EVar { A.txt = x; _ } ->
        decls := (x, inst) :: !decls;
        (* Stage 2: a caller variable reached only inside a reflected call
           (`len(append(xs, ys))`) still carries its own measure facts
           (`len(_) == 1`), which `len$x = $len(x)` then connects. *)
        if !Reflect_state.arm_on then !load_scope_measure_facts_ref x;
        Some (Smt.Const x)
      (* ── Tier 2 propagation ────────────────────────────────────────────────
         A CALL returning a value at this very datatype sort, whose callee has a
         PROVEN postcondition (an unproven one has already been cleared by
         [gate_unverified_posts]).  It becomes a fresh opaque constant of the
         sort, carrying the instantiated postcondition as an assumption — the
         datatype analogue of [reflect_scalar]'s call branch.
         The sort equality test is load-bearing: a postcondition about a value
         of some OTHER datatype says nothing about this one, and asserting it
         about this constant would be ill-sorted. *)
      (* Reflection stage 2 (§3.7): a reflected call at this datatype sort is
         its logic symbol over its reflected arguments. *)
      | A.EApp (A.EVar _, (_ :: _ as cargs), csp)
        when Reflect_state.stage2_call_at ~args:cargs csp -> (
        let sym = Option.get (Reflect_state.resolve_site csp) in
        let fs = Option.get (Reflect_state.sig_of sym) in
        let cargs = Reflect_state.args_at csp cargs in
        let rec elemize (s : Smt.sort) =
          match s with
          | Smt.SParam _ -> Smt.sdata "Elem"
          | Smt.SData (n, xs) -> Smt.SData (n, List.map elemize xs)
          | s -> s
        in
        if List.length cargs <> List.length fs.Reflect_state.fs_params then None
        else
          let parts =
            List.map2
              (fun a p ->
                match a, elemize p with
                | A.EVar { A.txt = x; _ }, (Smt.SData ("Elem", []) as srt) ->
                  decls := (x, srt) :: !decls; Some (Smt.Const x)
                | _, srt -> reflect_field a srt)
              cargs fs.Reflect_state.fs_params
          in
          if List.exists Option.is_none parts then None
          else Some (Smt.App (sym, List.map Option.get parts)))
      | A.EApp (A.EVar { A.txt = fname; _ }, cargs, _) -> (
        match postcond fname cargs with
        | Some (b, q, Some srt) when srt = adt ->
          incr ret_ctr;
          let nm = Printf.sprintf "%s$dt%d" fname !ret_ctr in
          let c = Smt.Const nm in
          decls := (nm, adt_sort adt) :: !decls;
          (* [q] is already in the CALLER's namespace (postcond_of substituted
             the actuals), so every remaining variable denotes itself.  A
             measure over the binder applies to [c]; a measure over any other
             term is reflected at the measure's own ADT sort. *)
          (* A caller variable in the contract (`member(key, keys(m))` after
             substitution) reflects through the caller's resolver; a BUILT-IN
             set measure over a caller name is that name's memoized set
             symbol, with the name's own scope promise loaded first. *)
          let rv n =
            if n = b || n = "_" then Some c
            else match foreign_var n with Some (t, d) -> decls := d :: !decls; Some t | None -> None
          in
          let rm m x =
            if is_builtin_set_measure m then begin
              if x = b || x = "_" then None
              else if Hashtbl.mem str_names x || is_recvar x || caller_scalar_of x <> Smt.SInt then None
              else begin
                !load_scope_measure_facts_ref x;
                measure_of_var m x
              end
            end
            else if not (is_axiom_measure m) then None
            else begin
              uses_axiom := true;
              if x = b || x = "_" then Some (Smt.App (m, [ c ]))
              else
                let a = Hashtbl.find axiom_measures m in
                Option.map
                  (fun t -> Smt.App (m, [ t ]))
                  (reflect_dt a (A.EVar { A.txt = x; A.span }))
            end
          in
          let rma m arg_term =
            if not (is_axiom_measure m) then None
            else
              match concrete_measure_app m arg_term with
              | Some n -> Some (Smt.IntLit n)
              | None -> uses_axiom := true; Some (Smt.App (m, [ arg_term ]))
          in
          (* A tester over the BINDER (`is_Some(_) == member(key, keys(m))`,
             `Map.get`'s contract) is the tester applied to this very
             constant; the constructor must belong to this datatype. *)
          let rt ctor arg =
            match arg with
            | A.EVar { A.txt = x; _ } when x = b || x = "_" ->
              (match ctor_of_adt adt ctor with
               | Some k -> Some (Smt.IsCtor (k, c))
               | None -> None)
            | _ -> None
          in
          let rmc m f cargs' = if is_call_measure m then set_of_call m f cargs' else None in
          (match smt_of ~resolve_var:rv ~resolve_measure:rm ~resolve_measure_app:rma
                   ~resolve_tester:rt ~resolve_str_lit:str_lit_const ~resolve_measure_call:rmc q with
           | Some qa -> push_user qa
           (* Untranslatable predicate: the constant stays unconstrained, which
              proves nothing in either direction — the call is simply skipped. *)
           | None -> ());
          Some c
        | _ -> None)
      | _ -> None
    and reflect_field a = function
      (* A String field (`Ent("a", rest)`, `Ent(s, rest)`): the literal's or
         the variable's `$Str` constant, so a `Set(String)` measure over the
         field sees the value.  `$Str` is a declared sort, not a datatype;
         sending it to [reflect_dt] failed the whole constructor.  Any other
         String expression stays unreflected, as before. *)
      | s when str_sorted s -> (
        match a with
        | A.ELit (A.LitString lit, _) -> reflect_str ("$fld$lit$" ^ lit) a
        | A.EVar { A.txt = x; _ } -> reflect_str ("$fld$var$" ^ x) a
        | _ -> None)
      | Smt.SData (sub, sargs) when sub <> "Elem" ->
        reflect_dt ?args:(if sargs = [] then None else Some sargs) sub a
      | (Smt.SInt | Smt.SBool | Smt.SFloat) as sort
        when (match absorb (reflect_scalar ~postcond ~sort sc a) with
              | Some _ -> true
              | None -> false) ->
        (* A SCALAR field whose actual the ordinary scalar reflection can
           place — a literal, a refined local, arithmetic over those — is
           reflected CONCRETELY (P3 design §4a).  Until 2026-09-13 every
           scalar field was erased to a fresh `_eN`, which is right for an
           opaque value (the arm below) and wrong for `PVec(3, …)`: a measure
           whose value IS that field (`Array.length`) then yielded `_e3`, and
           every bounds obligation over it was solver-undecided
           (specs/todos/2026-08-05-measure-over-scalar-ctor-field.md).
           [term_fits_sort] already admits a scalar term at a scalar field,
           so the datatype term stays well-sorted.  The reflection ran once
           in the guard; run it again for the term — [reflect_scalar] is
           pure apart from the decls/assumptions [absorb] just pushed, and
           pushing them twice is a duplicate [decls] entry the de-duplication
           below removes and a repeated assumption, both harmless. *)
        absorb (reflect_scalar ~postcond ~sort sc a)
      | sort ->
        (* element field, or an opaque scalar: irrelevant to a structural
           measure, and unknowable for a value-carrying one -> fresh const *)
        incr dt_counter;
        let nm = Printf.sprintf "_e%d" !dt_counter in
        decls := (nm, sort) :: !decls;
        Some (Smt.Const nm)
    in
    (* A constructor tester, in the predicate or in a path condition.  Its
       subject is reflected into the datatype sort the constructor belongs to:
       the refined binder (`_` or its name) stands for THIS call's actual
       argument, another parameter's name for that parameter's actual, and
       anything else — a caller-scope variable, a constructor literal — for
       itself.  [reflect_dt] turns a literal into `(Ctor …)` (so the tester
       decides concretely) and a variable into an opaque datatype constant (so
       an unconstrained value stays unknown and we keep silent). *)
    (* The datatype of the value a predicate name [arg] denotes (2026-11-02):
       the refined parameter's or the named parameter's DECLARED type, else the
       subject's own typechecker type.  [None] from a declared type means a
       type VARIABLE (any other known type that is not a variant is the
       sentinel, review round 3), and then the actual's own type decides;
       [None] overall means the value's type is a type variable or unknown. *)
    let subject_of arg =
      match arg with
      | A.EVar { A.txt = x; _ } when x = rp.binder || x = "_" -> self_actual
      | A.EVar { A.txt = x; _ } ->
        (match actual_of_name x with Some a -> a | None -> arg)
      | _ -> arg
    in
    let known_adt_of arg =
      let subject = subject_of arg in
      let param_adt idx =
        match Option.bind idx (fun i -> List.nth_opt sg.param_tys i) with
        | Some (Some ty) -> adt_of_decl_ty ty
        | _ -> None
      in
      (* A synthesized subject at [A.dummy_span] (the measure path's name
         lookup) has no type of its own: whatever the typechecker last
         recorded there is not its type (review round 5). *)
      let of_subject () =
        let sp = March_typecheck.Typecheck.span_of_expr subject in
        if sp = A.dummy_span then None else tc_adt_at sp
      in
      match arg with
      | A.EVar { A.txt = x; _ } when x = rp.binder || x = "_" ->
        (match param_adt (Some rp.idx) with Some a -> Some a | None -> of_subject ())
      | A.EVar { A.txt = x; _ } when List.mem_assoc x name_pos ->
        (match param_adt (List.assoc_opt x name_pos) with Some a -> Some a | None -> of_subject ())
      | _ -> of_subject ()
    in
    let resolve_tester ctor arg =
      let subject = subject_of arg in
      let known = known_adt_of arg in
      (* A TEST never resolves by the name alone (review round 4): a value
         whose type is unknown or a type variable may be of any datatype. *)
      match resolve_tested_ctor known ctor with
      | None -> None
      | Some (adt, ctor) ->
        (* The subject is a bare caller-scope name: load whatever the CALLER's
           own signature promises about its TAG first, so the promise and the
           goal meet on the one `Const x` symbol [reflect_dt] is about to
           build for it.  Mirrors the measure side's load-before-reflect. *)
        (match subject with
         | A.EVar { A.txt = x; _ } -> load_scope_tester_facts adt ctor x
         | _ -> ());
        (match reflect_dt adt subject with
         | Some t ->
           if not (List.mem adt !adt_sorts) then adt_sorts := adt :: !adt_sorts;
           Some (Smt.IsCtor (ctor, t))
         | None -> None)
    in
    let resolve_measure m name =
      let actual = if is_self name then Some self_actual else actual_of_name name in
      if quantified && (m = "len" || m = elts_measure)
         && Option.bind actual list_contract <> None then
        Option.map (fun t -> Smt.App ((if m = "len" then list_len_measure else list_elts_measure), [t]))
          (resolve_var name)
      else
      (* `len` OVERLOAD RESOLUTION.  The string meaning is taken only when the
         subject's DECLARED base type is String — the refinement's own base type
         for the binder, the callee's parameter type for a cross-argument name.
         Everything else falls through to the existing list handling unchanged,
         so list `len` keeps its meaning exactly. *)
      if m = "len" && string_len_available ()
         && ((is_self name && self_is_str) || ((not (is_self name)) && name_is_str name))
      then
        let key = if is_self name then "$self" else name in
        let actual = if is_self name then Some self_actual else actual_of_name name in
        mark_self name
          (match actual with
           | Some a -> Option.map (fun t -> Smt.App (strlen_fn, [ t ])) (reflect_str key a)
           | None -> None)
      else if is_axiom_measure m then (
        uses_axiom := true;
        let adt = Hashtbl.find axiom_measures m in
        (* BOTH spellings resolve against the SAME actual argument, exactly as
           the non-axiomatised branch below does — the anonymous `_`, the named
           binder and (for a cross-argument name) that parameter's own name all
           denote the value being passed.

           Until this, the self spellings routed to an UNCONSTRAINED datatype
           constant [self_dt_sym] instead, discarding [self_actual].  So
           `{Tree | size(_) > 0}` was decided only by `size`'s own axioms about
           an arbitrary tree — satisfiable both ways — and every call was
           SKIPPED, including `inner(Node(Leaf, 5, Leaf))` (provable: the
           recursion axioms compute 1) and `inner(Leaf)` (a real violation:
           they compute 0).  A contract in that shape enforced nothing at all,
           silently, while the same measure over ANOTHER parameter's name
           (`{Int | _ < size(t)}`) worked, because that path already reflected
           the actual.

           Reflecting the actual is also what lets the CALLER's own promise meet
           this goal: for `EVar x` [reflect_dt] yields `Const x` at the ADT sort,
           the same term [load_scope_measure_facts] phrases its assumption over.
           Hence the load below, before reflecting.

           The fallback keeps the previous behaviour where there is nothing to
           reflect (an actual that is neither a variable, a constructor literal,
           nor a call with a proven postcondition): an unconstrained constant,
           i.e. SAT, i.e. a skip. *)
        let actual = if is_self name then Some self_actual else actual_of_name name in
        (* The value must be KNOWN to be of the measure's datatype (review
           round 4): an actual of a type variable, of another datatype, or of
           a conflated name is not reflected at the measure's sort. *)
        if (match known_adt_of (A.EVar { A.txt = name; A.span = A.dummy_span }) with
            | Some a -> a <> adt
            | None -> not (untyped_harness ()))
        then None
        else
        match actual with
        | None ->
          decls := (name, adt_sort adt) :: !decls;
          Some (Smt.App (m, [ Smt.Const name ]))
        | Some a ->
          (match a with A.EVar { A.txt = x; _ } -> load_scope_measure_facts x | _ -> ());
          mark_self name
            (match reflect_dt ?args:(param_instance_args name) adt a with
             | Some t -> Some (Smt.App (m, [ t ]))
             | None ->
               if is_self name then begin
                 decls := (self_dt_sym, adt_sort adt) :: !decls;
                 Some (Smt.App (m, [ Smt.Const self_dt_sym ]))
               end
               else None))
      else
        (* A measure with no axioms (a user measure, or list `len`).  All three
           spellings of the refined value — the anonymous `_`, the named binder
           `v`, and the parameter's own name `xs` — denote the SAME value, so all
           three must resolve against the SAME actual argument.  Routing `_`/`v`
           to a fresh constant instead (as this did until 2026-07-27) made
           `{List(a) | len(_) > 0}` and `{v : List(a) | len(v) > 0}` reflect to
           an unconstrained non-negative integer: satisfiable, hence never a
           definite failure, hence SILENT.  The contract parsed, typechecked and
           checked nothing, while the third spelling worked — so a stdlib author
           following the documented `_` idiom got no enforcement at all, and
           renaming a parameter silently unenforced a working contract. *)
        let actual = if is_self name then Some self_actual else actual_of_name name in
        match actual with
        | Some a when is_builtin_set_measure m ->
          mark_self name
            (match if m = elts_measure then reflect_list_literal a else None with
             | Some t -> Some t
             | None ->
               (match a with
                | A.EVar { A.txt = x; _ } ->
                  load_scope_measure_facts x;
                  measure_of_var m x
                | A.EApp (A.EVar { A.txt = fname; _ }, cargs, _) -> set_of_call m fname cargs
                | _ when is_self name -> measure_of_var m self_dt_sym
                | _ -> None))
        | Some a ->
          mark_self name
            (match (if m = "len" then list_len a else None) with
             | Some n -> Some (Smt.IntLit n)
             | None -> (
                 match a with
                 (* The actual is a bare name.  Load whatever the CALLER's own
                    signature promises about its measures first, so the promise
                    and the goal meet on the one memoized `m$x` symbol. *)
                 | A.EVar { A.txt = x; _ } ->
                   load_scope_measure_facts x;
                   measure_of_var m x
                 (* Reflection stage 2: `len` of a REFLECTED call is the
                    list measure over its logic term, which its unfolding
                    and `$len`'s own equations then meet. *)
                 | A.EApp (A.EVar _, (_ :: _ as cargs), csp)
                   when m = "len" && Reflect_state.stage2_call_at ~args:cargs csp ->
                   (match reflect_dt list_adt a with
                    | Some t -> Some (Smt.App (list_len_measure, [ t ]))
                    | None -> if is_self name then measure_of_var m self_dt_sym else None)
                 (* The built-in `len` of a call: a constant carrying the
                    callee's proved postcondition, as for `elts`. *)
                 | A.EApp (A.EVar { A.txt = fname; _ }, cargs, _)
                   when is_call_measure m && set_of_call_available fname cargs ->
                   set_of_call m fname cargs
                 (* `Cons(h, t)` with a non-literal tail: `len`'s own
                    defining equation, `len(Cons(h, t)) == len(t) + 1`,
                    unfolded down the chain to a tail it can name.  Sound
                    because it IS the measure's definition; the tail's own
                    caller-scope promise is loaded exactly as for a bare
                    name above. *)
                 | A.ECon ({ A.txt = "Cons"; _ }, [ _; _ ], _)
                   when m = "len" && is_call_measure m ->
                   (match cons_len_term a with
                    | Some t -> Some t
                    | None -> if is_self name then measure_of_var m self_dt_sym else None)
                 (* A non-variable, non-literal actual (a call, a field…): no
                    symbol to share with the caller's facts.  For the binder
                    spellings keep the fresh non-negative constant — it is what
                    the two spellings resolved to before, and it stays SAT, so
                    the outcome is silence either way. *)
                 | _ when is_self name -> measure_of_var m self_dt_sym
                 | _ -> None))
        | None -> measure_of_var m name (* a caller-scope variable *)
    in
    (* [resolve_field] turns the predicate's `v.port` into the record's SMT
       selector applied to the term standing for the refined value.  Only the
       record path installs one; every other path keeps [smt_of]'s default
       (which returns None, dropping any field-bearing predicate). *)
    let resolve_field =
      let own =
        match mode with
        | `Record (sort_name, t) -> make_field_resolver rp.binder sort_name t
        | `Other | `Skip -> fun _ _ -> None
      in
      (* Then another callee parameter of record type (`_ > p.x`), its actual's
         record term; then a caller-scope record ([path_resolve_field], a
         lemma's own record parameter in its theorem). *)
      fun varname fname ->
        match own varname fname with
        | Some _ as t -> t
        | None ->
          if (not (is_self varname)) && callee_record_sort varname <> None then
            match callee_record_term varname, callee_record_sort varname with
            | Some t, Some s -> make_field_resolver varname s t varname fname
            | _ -> None
          else if (not (is_self varname)) && not (List.mem_assoc varname name_pos) then
            match List.assoc_opt varname re with
            | None -> None
            | Some sort_name ->
              (match make_field_resolver varname sort_name (Smt.Const varname) varname fname with
               | None -> None
               | Some t ->
                 decls := (varname, adt_sort sort_name) :: !decls;
                 if not (List.mem sort_name !adt_sorts) then adt_sorts := sort_name :: !adt_sorts;
                 Some t)
          else None
    in
    (* A measure applied to a non-variable term — `len(v.history)` where
       `v.history` is a field selector.  Mirrors check_post: evaluate
       concretely when we can (a concrete answer needs no quantified axioms,
       which is what keeps Z3 from returning `unknown`), otherwise fall back
       to a symbolic constant, or to the axiomatised application. *)
    let mapp_ctr = ref 0 in
    (* Memoized per (measure, term): two occurrences of `len(v.history)` in one
       predicate denote the same value and must share a constant, or a
       contradiction between them is lost. *)
    let mapp_cache : (string, Smt.term option) Hashtbl.t = Hashtbl.create 8 in
    let resolve_measure_app_record m arg_term =
      let key = m ^ "|" ^ Smt.render arg_term in
      match Hashtbl.find_opt mapp_cache key with
      | Some cached -> cached
      | None ->
        let result =
          if m = "len" then
            match concrete_len arg_term with
            | Some n -> Some (Smt.IntLit n)
            | None ->
              incr mapp_ctr;
              let nm = Printf.sprintf "len$app%d" !mapp_ctr in
              decls := (nm, Smt.SInt) :: !decls;
              push_structural (Smt.Ge (Smt.Const nm, Smt.IntLit 0));
              Some (Smt.Const nm)
          else if is_axiom_measure m then
            match concrete_measure_app m arg_term with
            | Some n -> Some (Smt.IntLit n)
            | None ->
              (* No concrete answer: use the axiomatised application, which
                 makes this VC need the quantified-axiom preamble. *)
              uses_axiom := true;
              Some (Smt.App (m, [ arg_term ]))
          else begin
            incr mapp_ctr;
            let nm = Printf.sprintf "%s$app%d" m !mapp_ctr in
            decls := (nm, Smt.SInt) :: !decls;
            if is_nonneg_measure m then push_structural (Smt.Ge (Smt.Const nm, Smt.IntLit 0));
            Some (Smt.Const nm)
          end
        in
        Hashtbl.add mapp_cache key result;
        result
    in
    (* `len(<expr>)` where the expression itself reflected to a term.  Two
       disjoint meanings, tried in order:
         - STRING: the term is one of OUR declared `Str` constants (e.g. an
           inline `len("abc")`) — main's rule, unchanged;
         - RECORD: the term is a field selector such as `len(v.history)` —
           evaluated concretely when possible, otherwise a symbolic constant or
           the axiomatised application.
       They cannot both match one term (a `Str` constant is never a selector),
       so the order is arbitrary and neither changes the other's behaviour. *)
    let resolve_measure_app m arg =
      match m, arg with
      | "len", Smt.Const c when string_len_available () && Hashtbl.mem str_names c ->
        Some (Smt.App (strlen_fn, [ arg ]))
      (* Stage 2: `len` of a reflected call's term (`len(append(xs, ys))` in a
         lemma's theorem) is the list measure over it, which the call's
         unfolding and `$len`'s own equations meet -- the subject arm's rule. *)
      (* …a reflected String result's (D9): its byte length. *)
      | "len", Smt.App (f, _)
        when !Reflect_state.arm_on && string_len_available ()
             && (match Reflect_state.sig_of f with Some s -> s.Reflect_state.fs_ret = Reflect_state.str_sort | None -> false) ->
        Some (Smt.App (strlen_fn, [ arg ]))
      | "len", Smt.App (f, _) when !Reflect_state.arm_on && (Reflect_state.is_sym f || Reflect_state.is_instance f) ->
        Some (Smt.App (list_len_measure, [ arg ]))
      (* …and of a list constructor term (`len(Cons(h, acc))` in an induction
         hypothesis), which `$len`'s axioms evaluate. *)
      | "len", Smt.Ctor (k, _, _)
        when !Reflect_state.arm_on
             && List.mem k (Option.value ~default:[] (Hashtbl.find_opt adt_ctors list_adt)) ->
        Some (Smt.App (list_len_measure, [ arg ]))
      | _ ->
        (match mode with
         | `Record _ -> resolve_measure_app_record m arg
         | `Other | `Skip -> None)
    in
    (* Pre-reflect a String binder before the path conditions are translated, so
       a caller variable mentioned by a guard is already known to be `Str`-sorted
       and both occurrences agree on a sort. *)
    if self_is_str then ignore (resolve_var rp.binder);
    (* ── Caller-namespace resolvers, for the PATH CONTEXT only ─────────────
       A path condition was collected at the call site, so every name in it is
       a CALLER variable and denotes itself.  Routing it through the predicate
       resolvers above (which consult [rp.binder] and [actual_of_name]) would
       silently re-point it at the callee's actuals whenever the caller happens
       to use the same identifier as a callee parameter or as the refinement's
       named binder — reporting `y = None` from a fact about an unrelated
       caller `o`.  A caller variable therefore always reflects to `Const name`
       — the very term [reflect_scalar]/[reflect_dt] give an `EVar` actual, so
       when the argument really IS that variable the two sides still meet on
       the same SMT symbol and the narrowing keeps working. *)
    (* The constructors the goal predicate tests (`is_Some(_)` -> `Some`). *)
    let goal_ctors : string list =
      let rec go (e : A.expr) : string list =
        match e with
        | A.EApp (A.EVar { A.txt = t; _ }, args, _) ->
          (match ctor_of_tester t, args with
           | Some c, [ _ ] -> [ c ]
           | _ -> [])
          @ List.concat_map go args
        | A.EApp (f, args, _) -> go f @ List.concat_map go args
        | A.ETuple (args, _) | A.ECon (_, args, _) -> List.concat_map go args
        | _ -> []
      in
      List.sort_uniq compare (go rp.pred)
    in
    let path_resolve_var name =
      (* A name already declared into the `Str` sort denotes ITSELF at that
         sort.  [reflect_scalar] would unconditionally declare it `Int`, and a
         VC declaring one symbol at two sorts makes z3 emit an error line — the
         failure mode that desynchronises the shared `z3 -in` channel and
         silently switches refinement checking off for the rest of the
         compilation.  So the string sort wins here, exactly as it does in
         [resolve_var]'s caller-scope fallback. *)
      if Hashtbl.mem str_names name then Some (Smt.Const name)
      (* A caller `String` the typechecker recorded (design B3) takes the same
         route, declared into `Str` on first sight. *)
      else if caller_is_str name then reflect_str ("$caller$" ^ name) (A.EVar { A.txt = name; A.span })
      (* Same rule for a caller-scope RECORD: it is declared at its datatype
         sort by [path_resolve_field], so it must never also be reflected as a
         scalar.  Returning None drops the sub-term — and with it the whole
         condition — which only loses a fact. *)
      else if is_recvar name then None
      (* A caller DATATYPE value (design B3): the opaque datatype constant
         [reflect_dt] builds for it, the very term a tester or an actual over
         the same name reflects to — so `if o == p do unwrap(o)` compares two
         `Option` constants instead of declaring `o` an Int beside the goal's
         `M_Option`.  The name's own tag promise is loaded first for every
         constructor the goal tests, under [load_scope_tester_facts]' rules. *)
      else if caller_dt name <> None then begin
        let adt = Option.get (caller_dt name) in
        List.iter
          (fun c -> Option.iter (fun k -> load_scope_tester_facts adt k name) (ctor_of_adt adt c))
          goal_ctors;
        (* A tuple at its instance (S3): the goal declares a tuple-typed
           parameter at `$Tup2(Int, Int)`, so the guard's copy of the same
           name must not be the bare `$Tup2`. *)
        let args =
          match caller_sort_of name with
          | Some (Smt.SData (a, args)) when is_tuple_adt a -> Some args
          | _ -> None
        in
        match reflect_dt ?args adt (A.EVar { A.txt = name; A.span }) with
        | Some t ->
          if not (List.mem adt !adt_sorts) then adt_sorts := adt :: !adt_sorts;
          Some t
        | None -> None
      end
      else
        absorb
          (reflect_cached ("$path$" ^ name) (fun () ->
               reflect_scalar ~postcond ~sort:(caller_scalar_of name) sc
                 (A.EVar { A.txt = name; A.span })))
    in
    (* `c.port` in a PATH CONDITION.  The name is a CALLER variable, so it
       denotes itself: the record's SMT selector applied to `Const c` — the very
       term [record_self] gives a record actual that IS that variable, so a
       guard and the goal meet on one constant.  A name outside [recenv] yields
       None and the condition is dropped (sound, just weaker). *)
    let path_resolve_field varname fname =
      match List.assoc_opt varname re with
      | None -> None
      | Some sort_name ->
        let c = Smt.Const varname in
        (match make_field_resolver varname sort_name c varname fname with
         | None -> None
         | Some t ->
           decls := (varname, adt_sort sort_name) :: !decls;
           if not (List.mem sort_name !adt_sorts) then adt_sorts := sort_name :: !adt_sorts;
           Some t)
    in
    let path_resolve_measure m name =
      if is_axiom_measure m then (
        uses_axiom := true;
        let adt = Hashtbl.find axiom_measures m in
        decls := (name, adt_sort adt) :: !decls;
        Some (Smt.App (m, [ Smt.Const name ])))
      (* `len` over a name ALREADY declared into the `Str` sort is the string
         length, i.e. the same `($strlen name)` the predicate side produces —
         and the caller's `name` is the very constant it produced it over (the
         binder is pre-reflected just above, before path translation, exactly so
         that this holds).  Without this the two sides split: the predicate says
         `($strlen t)` while the guard said `len$t`, an unrelated Int constant,
         and no string guard could ever discharge a string obligation.
         [path_resolve_var] applies the identical `str_names` rule to plain
         occurrences, so this keeps measure and variable positions at one sort.

         Unreachable from source until the byte-length aliases existed — March
         has no callable `len`, so a guard could not mention this measure. *)
      else if m = "len" && string_len_available () && Hashtbl.mem str_names name then
        Some (Smt.App (strlen_fn, [ Smt.Const name ]))
      else if m = "len" && caller_is_str name then
        Option.map (fun t -> Smt.App (strlen_fn, [ t ]))
          (reflect_str ("$caller$" ^ name) (A.EVar { A.txt = name; A.span }))
      else begin
        (* A measure over a caller NAME in a path condition: load that name's
           own promise first, as every other reader of `m$name` does
           ([cons_len_term], [set_of_call]'s [rm]).  Inside `Cons(_, xt) ->`
           on a parameter `xs : {List(Int) | len(_) == n}` the path holds
           `len(xs) == len(xt) + 1`; the goal of `need(n - 1, xt)` is over
           `len$xt`, so `xs` is no actual and nothing else loaded
           `len$xs == n`.  The narrowing then connected to nothing and the call
           was solver-undecided (specs/progress/2026-11-08-list-length-recursion-gap.md). *)
        if (not (is_recvar name)) && not (Hashtbl.mem str_names name) then
          load_scope_measure_facts name;
        measure_of_var m name
      end
    in
    let path_resolve_tester ctor arg =
      (* A tag test on a LIST is a statement about its length, and saying it that
         way is what connects a `match` arm to a `len` contract:

           match xs do Nil -> Err(…) | _ -> Ok(mean(xs)) end

         The `_` arm carries `not is_Nil(xs)` (pushed by the arm-order exclusion
         in [visit]), and `mean`'s precondition is about `len(xs)`.  Routed
         through the datatype encoding below those are two unrelated facts — a
         tester over an opaque datatype constant, and an integer — so the arm
         proved nothing and every safe-wrapper in the stdlib carried permanent
         unprovable debt.  Translating the tester onto the SAME memoized `len$x`
         symbol the goal uses closes the gap with no datatype declaration and no
         quantified axiom:

           is_Nil(xs)   <->  len(xs) = 0
           is_Cons(xs)  <->  len(xs) > 0

         Both are exact for lists, and `len >= 0` is already asserted by
         [measure_of_var], so `not (len$xs = 0)` gives z3 `len$xs > 0` directly.

         Gated on the constructor belonging to the BUILT-IN List sort: a user
         ADT is free to have its own `Nil`, and a `len` claim about that would be
         invented rather than derived. *)
      let list_sort = adt_sort_name "List" in
      (* The tester's datatype by the caller value's own type (2026-11-02). *)
      (* A test: by the caller value's own type only (review round 4). *)
      let resolved =
        resolve_tested_ctor (tc_adt_at (March_typecheck.Typecheck.span_of_expr arg)) ctor
      in
      match arg, Option.map fst resolved with
      | A.EVar { A.txt = x; _ }, Some adt
        when adt = list_sort && (ctor = "Nil" || ctor = "Cons") ->
        (match measure_of_var "len" x with
         | Some len_x ->
           let len_fact =
             if ctor = "Nil" then Smt.Eq (len_x, Smt.IntLit 0) else Smt.Gt (len_x, Smt.IntLit 0)
           in
           (* Stage 2 (reflection design §4.4) also states the tag on the
              datatype constant an unfolding's guard reads: `cat$r(xs, ys)`
              is decided by `xs = Nil`, which `len$xs = 0` alone does not
              say.  Stage 1 keeps today's query byte for byte. *)
           if not !Reflect_state.arm_on then Some len_fact
           else (
             match Option.bind resolved (fun (adt, k) -> Option.map (fun t -> (adt, k, t)) (reflect_dt adt arg)) with
             | Some (adt, k, t) ->
               if not (List.mem adt !adt_sorts) then adt_sorts := adt :: !adt_sorts;
               Some (Smt.And (len_fact, Smt.IsCtor (k, t)))
             | None -> Some len_fact)
         | None -> None)
      | _ ->
      match resolved with
      | None -> None
      | Some (adt, k) ->
        (match reflect_dt adt arg with
         | Some t ->
           if not (List.mem adt !adt_sorts) then adt_sorts := adt :: !adt_sorts;
           Some (Smt.IsCtor (k, t))
         | None -> None)
    in
    (* Translate the path conditions into assumptions (dropping any that fall
       outside the supported fragment — sound, just weaker).  Names resolve in
       the CALLER's namespace; string literals still reflect to this VC's `Str`
       constants so a guard mentioning one lines up with the predicate. *)
    (* ── A refined SCALAR local mentioned by a guard carries its own fact ──
       `let present = Set.contains(s, x, cmp)` files `present` in [sc] with
       the callee's (proven or assumed) Bool postcondition; `if present do …`
       then names it.  Until 2026-09-13 the guard reflected `present` as an
       unconstrained INT constant (the caller-scope default), which the
       Boolean-position guard dropped, and the fact never connected.  So:
       pin the name to its scope sort FIRST (so [path_resolve_var] declares
       it right), then load the entry's predicate over that same symbol,
       through the caller's own resolvers — the identical discipline
       [reflect_scalar]'s refined-local arm applies to an ACTUAL. *)
    let scalar_path_facts_loaded : (string, unit) Hashtbl.t = Hashtbl.create 4 in
    let rec guard_names (e : A.expr) : string list =
      match e with
      | A.EVar { A.txt; _ } -> [ txt ]
      | A.EApp (f, args, _) -> guard_names f @ List.concat_map guard_names args
      | A.ECon (_, args, _) | A.ETuple (args, _) -> List.concat_map guard_names args
      | A.EField (r, _, _) | A.EAnnot (r, _, _) -> guard_names r
      | _ -> []
    in
    (* Caller names some USER assumption actually constrains: a scope fact
       loaded over the name, or a translated path condition mentioning it.
       Read by the definite-failure rule under [~goal_scope_facts]. *)
    let constrained_names : (string, unit) Hashtbl.t = Hashtbl.create 4 in
    let load_scalar_name_fact x =
      if not (Hashtbl.mem scalar_path_facts_loaded x) then begin
        Hashtbl.replace scalar_path_facts_loaded x ();
        match List.assoc_opt x sc with
        | Some (b, q, m) when scalar_sort_of_marker m <> None
                           && not (Hashtbl.mem str_names x) && not (is_recvar x) ->
          let srt = scalar_sort_or_int m in
          if srt <> Smt.SInt then Hashtbl.replace caller_scalar x srt;
          let xc = Smt.Const x in
          decls := (x, srt) :: !decls;
          let rv n =
            if n = b || n = "_" || n = x then Some xc
            else match foreign_var n with Some (t, d) -> decls := d :: !decls; Some t | None -> None
          in
          (match smt_of ~resolve_var:rv ~resolve_measure:foreign_measure
                   ~resolve_str_lit:str_lit_const q with
           | Some qa -> Hashtbl.replace constrained_names x (); push_user qa
           | None -> ())
        | _ -> ()
      end
    in
    load_name_fact_ref := load_scalar_name_fact;
    List.iter (fun (cond, _) -> List.iter load_scalar_name_fact (guard_names cond)) path;
    (* [~goal_scope_facts]: the GOAL is in the caller's namespace (an element
       demand moved there by [Refine_check.instantiate_entry], `_ < k` for
       `need_lt(ys, k)`), so a name it mentions that is neither the subject
       nor a parameter of [sg] is a caller-scope variable exactly as a
       guard's name is ([resolve_var]'s caller-scope arm), and carries its
       scope fact the same way.  Off for every other caller: a scalar
       contract's goal is in the CALLEE's namespace, where such a name has
       no business being read as the caller's (design 2026-10-18
       element-flow follow-ups, phase 0). *)
    if goal_scope_facts then
      List.iter
        (fun x -> if not (is_self x) && not (List.mem_assoc x name_pos) then load_scalar_name_fact x)
        (guard_names rp.pred);
    (* …and so is a name an ACTUAL's own scope fact mentions (design
       2026-10-18 element-flow follow-ups, phase 4): a relational element
       return read at the call's actuals puts `$elem : {_ < k}` in scope for
       `sum_small(below(k))`, and `k`'s own fact (`k <= 10`) is what
       discharges it.  [subject_facts] keeps each such predicate with the
       names that denote the actual itself, for the definite-failure rule
       below. *)
    let subject_facts =
      if not goal_scope_facts then []
      else
        List.filter_map
          (function
            | A.EVar { A.txt = x; _ } ->
              (match List.assoc_opt x sc with
               | Some (b, q, _) -> Some ([ b; "_"; x ], q)
               | None -> None)
            | _ -> None)
          args
    in
    List.iter
      (fun (own, q) ->
        List.iter
          (fun x ->
            if not (List.mem x own) && not (is_self x) && not (List.mem_assoc x name_pos) then
              load_scalar_name_fact x)
          (guard_names q))
      subject_facts;
    (* Does the query see the whole path to this call?  Not when a
       condition did not translate exactly (dropped, or stood up as a call
       constant carrying at most a postcondition), nor under the walk's
       opaque marker ([opaque_path_marker]).  Read by the definite-failure
       rule below: a model of an incomplete path may be a state the program
       never reaches (review of 8e5c15c48). *)
    let path_incomplete = ref (path_is_opaque path) in
    let opaque_names = path_opaque_names path in
    (* Reflection's call-result facts (§3.7): `let r = f(x)` with [f]
       reflected gives `r == f(x)`, which stage 2 translates to
       `r = f$r(x)`.  Stage 1 adds nothing (the query is today's) and only
       notes that stage 2 has something to say. *)
    let path =
      if not !Reflect_state.active then path
      else
        let facts =
          List.filter_map
            (fun (k, rhs) ->
              match rhs with
              | A.EApp (A.EVar { A.span = fsp; _ }, _ :: _, rsp) when Reflect_state.resolve_site rsp <> None ->
                if not !Reflect_state.arm_on then (Reflect_state.frontier_seen := true; None)
                else
                  Some
                    ( A.EApp (A.EVar { A.txt = "=="; A.span = fsp }, [ A.EVar { A.txt = k; A.span = fsp }; rhs ], fsp),
                      false )
              (* A constructor value, `let a = AMsg(f, t)`: `a == AMsg(f, t)`
                 ([Refine_scope.let_ctor_value]; recorded by [visit]). *)
              | A.ECon (_, _, csp) when !Reflect_state.arm_on && let_ctor_value rhs ->
                Some
                  ( A.EApp (A.EVar { A.txt = "=="; A.span = csp }, [ A.EVar { A.txt = k; A.span = csp }; rhs ], csp),
                    false )
              | _ -> None)
            lets
        in
        path @ facts
    in
    List.iter
      (fun (cond, negated) ->
        if List.exists (fun x -> List.mem x opaque_names) (guard_names cond) then path_incomplete := true;
        match
          smt_of ~vocab:false ~resolve_var:path_resolve_var ~resolve_measure:path_resolve_measure
            ~resolve_field:path_resolve_field
            ~term_decls:(fun () -> !decls) ~resolve_measure_app ~resolve_tester:path_resolve_tester
            ~resolve_str_lit:str_lit_const cond
        with
        | Some t ->
          List.iter (fun x -> Hashtbl.replace constrained_names x ()) (guard_names cond);
          push_user (if negated then Smt.Not t else t)
        | None ->
          path_incomplete := true;
          (* A guard that IS a call (`if Set.contains(s, x, cmp) do …`, or its
             negation): stand the call up as a Bool constant carrying the
             callee's postcondition, exactly as an ACTUAL in Bool position
             would be, and use that constant as the fact.  Nothing is
             invented — a callee with no usable postcondition yields an
             unconstrained constant, i.e. no fact at all. *)
          let call, inner_neg =
            match cond with
            | A.EApp (A.EVar { A.txt = "not"; _ }, [ inner ], _) -> (inner, true)
            | c -> (c, false)
          in
          (match call with
           | A.EApp (A.EVar { A.txt = f; _ }, _, _)
             when not (List.mem f predicate_operators)
                  && not (is_measure_app f && not (is_builtin_set_measure (measure_name f))) ->
             (match
                reflect_scalar ~postcond ~foreign_var ~foreign_measure ~foreign_measure_call:rmc_scalar
                  ~foreign_field:arg_resolve_field ~sort:Smt.SBool sc call
              with
              | Some (t, ds, asms) ->
                List.iter (fun d -> decls := d :: !decls) ds;
                List.iter push_user asms;
                List.iter (fun x -> Hashtbl.replace constrained_names x ()) (guard_names cond);
                let t = if inner_neg then Smt.Not t else t in
                push_user (if negated then Smt.Not t else t)
              | None -> ())
           | _ -> ()))
      path;
    (* [`Skip]: a record parameter whose actual could not be reflected — build
       no goal at all, so neither discharge runs and the call is passed over. *)
    (* [pred_fail_expr] captures [smt_of_r]'s [Error] — the innermost
       sub-expression of [rp.pred] that failed to reflect — for the
       `Unreflectable_predicate` filing below, WITHOUT changing which branch
       of the outer [match] runs: [`Skip] never calls [smt_of_r] at all (the
       ref stays [None], and is never read on that path), and [Ok]/[Error]
       collapse to [Some]/[None] exactly as [smt_of] did, so the wellsorted
       and Sort_conflict arms below are untouched. *)
    let pred_fail_expr = ref None in
    (match
       (match mode with
        | `Skip -> None
        | `Other | `Record _ ->
          (match
             smt_of_r ~term_decls:(fun () -> !decls) ~resolve_var ~resolve_measure ~resolve_field ~resolve_measure_app
               ~resolve_tester ~resolve_str_lit:str_lit_const rp.pred
           with
           | Ok t -> Some t
           | Error e ->
             pred_fail_expr := Some e;
             None))
     with
     | None ->
       (* Two different causes reach this arm and they must not be conflated:
          the SUBJECT (the actual argument) not reflecting, versus the
          PREDICATE itself not translating.  `Skip` is always the former.  For
          `Other`, a memo table tells the two apart AFTER THE FACT, without
          forcing a reflection the predicate would never have attempted on
          its own: if the predicate never mentions the binder as a bare
          scalar (e.g. it only ever appears inside a MEASURE application,
          such as Tier 2 induction's `size(t) < 1`, which resolves through
          [resolve_measure]/[resolve_measure_app] and never touches either
          memo), the failure must be the predicate's.  Forcing the reflection
          unconditionally here — the first attempt at this task — broke
          exactly that case: a Tree actual whose own scalar reflection fails
          (Tree is not Int) but whose MEASURE the induction machinery proves
          anyway, filed as a false `unreflectable-subject` before the
          induction had a chance to run (`test tier2-induction`, 4 fixtures
          reddened).

          The memo consulted depends on the subject's own sort: a String self
          is pre-reflected EAGERLY, unconditionally, before path translation
          (`if self_is_str then ignore (resolve_var rp.binder)`, above), so
          [str_reflected]'s `"$self"` entry is always populated by the time
          this arm runs and needs no special-casing beyond reading the right
          table. Every other scalar sort goes through [reflect_cache] instead,
          the SAME memo [resolve_var]'s `is_self` branch populates under the
          key `"$self"` lazily, only if the predicate actually reached a bare
          occurrence of the binder. In both tables a present-but-`Some` entry
          means the subject reflected fine (to a compound term [mark_self]
          does not track, e.g. an arithmetic actual) and some OTHER conjunct
          is what failed — still the predicate's fault. *)
       let self_reflection_failed =
         if self_is_str then Hashtbl.find_opt str_reflected "$self" = Some None
         else
           match Hashtbl.find_opt reflect_cache "$self" with
           | Some None -> true
           | Some (Some _) | None -> false
       in
       (* [pred_str] falls back to the literal placeholder `<predicate>` for
          an actual it cannot render as source syntax (an `if`, a lambda
          passed to another call, …) — see [refine_scope.ml]'s printer.
          Naming the argument `<predicate>` in the message is worse than
          naming nothing: it reads as if that were the user's own spelling.
          When the actual renders to the placeholder, name the PARAMETER
          instead, from [sg.param_names] — the SAME lookup the VIOLATION
          message below this arm uses to print ``argument `n` of `pos` ``.
          [rp.binder] is the wrong fallback here: it is the refinement's own
          binder spelling, usually the anonymous `_` (as in `{Int | 0 <= _ &&
          _ < 4}`), which is not a name the user's call site ever mentions and
          would leave the message pointing at nothing legible.

          The fallback names a PARAMETER, not the call site's own text, so
          the phrase has to say so explicitly: "the argument passed for
          `s`" rather than "the argument `s`", which would misread `s` as
          the caller's own expression. *)
       let self_display =
         let rendered = pred_str self_actual in
         if rendered <> "<predicate>" then Printf.sprintf "the argument `%s`" rendered
         else
           let pname =
             match List.nth_opt sg.param_names rp.idx with
             | Some pname when pname <> "" -> pname
             | _ -> rp.binder
           in
           Printf.sprintf "the argument passed for `%s`" pname
       in
       (* A SIBLING parameter's actual failing to reflect is the subject's
          fault too, not the predicate's: `at(i, lane(4))` against `i : {Int |
          _ < n}` reflects `i` fine and then fails on `n`, whose actual is
          the opaque call.  [resolve_var] memoises that failure under the
          sibling's own name (`Some None`), so read it back rather than
          blame `_ < n` for "having no SMT translation" — the predicate is
          entirely inside the fragment.  Only entries keyed by one of the
          callee's OTHER parameter names count; `"$path$…"` keys are path
          facts the translator already dropped by design, and a present
          `Some (Some _)` entry reflected fine (specs/2026-09-13-refinement-
          p3-designs.md §3; specs/todos/2026-09-03-sibling-parameter-…). *)
       let sibling_failures =
         List.filter_map
           (fun (pname, i) ->
             if i = rp.idx || pname = "" then None
             else
               match Hashtbl.find_opt reflect_cache pname with
               | Some None -> Some (pname, i)
               | _ -> None)
           name_pos
       in
       let sibling_display =
         match sibling_failures with
         | [] -> ""
         | (pname, i) :: rest ->
           let actual =
             match List.nth_opt args i with
             | Some a when pred_str a <> "<predicate>" -> Printf.sprintf " (`%s`)" (pred_str a)
             | _ -> ""
           in
           let more =
             match List.length rest with
             | 0 -> ""
             | 1 -> " (and one more parameter's argument)"
             | n -> Printf.sprintf " (and %d more parameters' arguments)" n
           in
           Printf.sprintf
             "the argument passed for `%s`%s, which the predicate `%s` depends on%s"
             pname actual (pred_str rp.pred) more
       in
       (* The subject is a call with no postcondition: a closed scalar demand
          on it may still hold of every value its callee can return
          ([cx.demand], design 2026-10-18 element-flow follow-ups §3.2).  A
          refuted source is a skip, never a violation (§3.4). *)
       let from_sources =
         match mode, cx.demand, self_actual with
         | `Other, Some f, A.EApp (A.EVar _, _, _) when self_reflection_failed ->
           f cx ~span self_actual (rp.binder, rp.pred, rp.sort)
         | _ -> `Na
       in
       (match from_sources with
       | `Proved -> note Obligation.Proved
       | `Unproved r -> note (Obligation.Skipped r)
       | `Na ->
       note
         (Obligation.Skipped
            (match mode with
             | `Skip -> Obligation.Unreflectable_subject self_display
             | `Other when self_reflection_failed ->
               Obligation.Unreflectable_subject self_display
             | `Other when sibling_failures <> [] ->
               Obligation.Unreflectable_subject sibling_display
             | `Other | `Record _ ->
               let leaf = Option.value !pred_fail_expr ~default:rp.pred in
               Obligation.Unreflectable_predicate
                 (pred_str leaf, division_outside_fragment_hint leaf))))
     | Some goal when not (wellsorted (Hashtbl.mem str_names) goal) ->
       (if Sys.getenv_opt "MARCH_REFLECT_DEBUG" = Some "3" then prerr_endline ("SC1 " ^ Smt.render goal));
       note (Obligation.Skipped Obligation.Sort_conflict)
     | Some goal ->
       (* de-duplicate decls (a symbol may be requested twice) *)
       let decls =
         List.fold_left
           (fun acc d -> if List.mem d acc then acc else d :: acc)
           [] !decls
       in
       (* A symbol declared into the `Str` sort must NOT also be declared `Int`
          by some other reflection path: z3 rejects the duplicate, and a single
          error line desynchronises the shared `z3 -in` channel, silently
          disabling refinement checking for the remainder of the compilation.
          Every producer is supposed to consult [str_names] first; this is the
          one place that can guarantee it, so it is enforced here as well.  Any
          term that still refers to such a symbol as an Int is ill-sorted and
          is dropped by [wellsorted] below. *)
       let decls =
         List.filter
           (fun (n, s) -> not (s = Smt.SInt && Hashtbl.mem str_names n))
           decls
       in
       if sort_conflict decls then begin
         (if Sys.getenv_opt "MARCH_REFLECT_DEBUG" = Some "3" then prerr_endline ("SC2 " ^ String.concat "," (List.map (fun (n, s) -> n ^ ":" ^ Smt.string_of_sort s) decls)));
         note (Obligation.Skipped Obligation.Sort_conflict) end
       else
       (* Drop ill-sorted assumptions.  Weakening the hypothesis set can only
          make BOTH discharges harder, so this can only turn a report into a
          skip — never the reverse. *)
       let assumptions = List.filter (wellsorted (Hashtbl.mem str_names)) !assume in
       (* Now the declarations are final, so which symbols are floats is known:
          rewrite every ordinary comparison over two floats into its IEEE form,
          then drop anything that still mixes a float with an Int. *)
       let sort_of n = List.assoc_opt n decls in
       let is_float n = sort_of n = Some Smt.SFloat in
       let goal = fp_rewrite is_float goal in
       if not (float_wellsorted is_float goal && formula_wellsorted sort_of goal) then
         note (Obligation.Skipped Obligation.Float_sort_gate)
       else
       let assumptions =
         List.filter_map
           (fun a ->
             let a = fp_rewrite is_float a in
             if float_wellsorted is_float a && formula_wellsorted sort_of a then Some a
             else None)
           assumptions
       in
       (* Settle every sort the producers left open — set elements, datatype
          instances, opaque payload constants — or skip on a contradiction; see
          [resolve_sorts].  Runs on the finished declaration list. *)
       match resolve_sorts decls goal assumptions with
       | None ->
         (if Sys.getenv_opt "MARCH_REFLECT_DEBUG" = Some "3" then prerr_endline ("SC3 " ^ Smt.render goal ^ " | " ^ String.concat "," (List.map (fun (n, s) -> n ^ ":" ^ Smt.string_of_sort s) decls)));
         note (Obligation.Skipped Obligation.Sort_conflict)
       | Some (decls, goal, assumptions, measure_instances) ->
       let assumptions = card_facts decls goal assumptions in
       let sort_of n = List.assoc_opt n decls in
       (* Rejected speculative scope facts must not leave an anonymous
          placeholder declaration in a quantified query. `_` is not a legal
          SMT constant name, and has no free occurrence in the surviving VC. *)
       let decls =
         if quantified && not (List.exists (fun t -> List.mem "_" (Smt.free_names t)) (goal :: assumptions))
         then List.filter (fun (n, _) -> n <> "_") decls else decls in
       let vc = { Smt.decls; assumptions; goal } in
       (* [user_assumptions]: the SAME two-step filter (sort-wellsortedness,
          then float-rewrite-and-wellsortedness) applied to [user_assume]
          instead of [assume] — i.e. every USER-derived assumption that
          survived exactly the same gates the real [vc.assumptions] did,
          minus the encoder's own well-formedness axioms (see
          [user_assume]'s comment above).  This is what [Undecided.diagnose]
          gets handed for its "nothing constrains it" check, so a `len$x >=
          0` axiom the CHECKER emitted can never make a genuinely-unguarded
          subject look constrained, while a real user guard of the exact
          same shape (`if List.length(xs) >= 0 do …`, however redundant)
          still counts — it was pushed at the path-condition site, not the
          measure's well-formedness site, so it lands in [user_assume]
          regardless of what it looks like. *)
       let user_assumptions =
         List.filter_map
           (fun a ->
             let a = fp_rewrite is_float a in
             if float_wellsorted is_float a && formula_wellsorted sort_of a then Some a
             else None)
           (List.filter (wellsorted (Hashtbl.mem str_names)) !user_assume)
       in
       (* Attach the (expensive) axiom preamble only when an axiomatised
          measure was reflected, the datatype declarations only when a
          constructor tester was, and the `$Str` sort only when a string was.
          When measure and ADT both fire, the measure preamble already declares
          `Elem` and its own covered sorts, so the ADT half must not redeclare
          them — z3 rejects a duplicate sort inside one push, and one such
          error line desynchronises the shared solver channel.  The string
          preamble declares only `$Str`/`$strlen`, names no other preamble can
          produce, so it composes with either or both unconditionally.

          A RECORD subject seeds its sort into [adt_sorts] (see [mode]), so it
          rides this same path and inherits the same deduplication — which is
          what makes a VC mentioning a record AND a tester AND a string emit
          each sort exactly once. *)
       let preamble =
         let m = if !uses_axiom then !measure_preamble else "" in
         let a =
           if !adt_sorts = [] then ""
           else
             adt_vc_preamble
               ~skip:(fun s -> m <> "" && Hashtbl.mem measure_preamble_sorts s)
               ~skip_elem:(m <> "") !adt_sorts
         in
         let s = if !uses_string then string_preamble else "" in
         let ma = match m, a with "", x | x, "" -> x | x, y -> x ^ "\n" ^ y in
         let mas = match ma, s with "", x | x, "" -> x | x, y -> x ^ "\n" ^ y in
         (* The set sorts come LAST: their `define-sort`s name `Elem` and
            `$Str`, which the preambles above may already have declared. *)
         let contains hay needle =
           let n = String.length needle and h = String.length hay in
           let rec at i = i + n <= h && (String.sub hay i n = needle || at (i + 1)) in
           at 0
         in
         (* The datatype instances the query mentions that no preamble above
            declares, then any measure [resolve_sorts] renamed to an instance
            (only alongside the measure preamble that declares its template). *)
         let mas =
           mas
           ^ query_instance_preamble ~declared:mas ~measures:(m <> "") vc.Smt.decls vc.Smt.goal
               vc.Smt.assumptions measure_instances
         in
         mas
         ^ set_preamble ~elem_declared:(contains mas "(declare-sort Elem 0)")
             ~str_declared:(s <> "") ~measure_attached:(m <> "") vc
         (* Last: an abstract symbol's argument sort is declared above. *)
         ^ abstract_preamble vc
       in
       (* Report a violation ONLY when the precondition can *never* hold under
          the assumptions (a definite failure).  If it merely *might* fail
          (e.g. a symbolic, unknown length), that is unprovable either way and
          we stay silent — no false positives.

          - discharge(goal=G) Verified  => G always holds        => pass
          - else discharge(goal=¬G) Verified => G never holds     => violation
          - otherwise (G depends on unknowns / solver unsure)     => skip *)
       (* One abstract symbol at two sort tuples cannot be declared (multi-arg
          design §3a): refused, like any other sort conflict. *)
       if abs_sort_conflict vc then note (Obligation.Skipped Obligation.Sort_conflict)
       else
       let first = Refine.discharge_reported ~capture ~root ~preamble vc in
       proof_query := !Refine.last_proof_query;
       (match first with
        | Refine.Verified -> note Obligation.Proved
        (* A termination metric is proved or not; there is no "definite
           failure" to look for, no witness to run and no diagnosis to give
           (see [Decreases]).  The model, minus the synthetic `$` names, is
           the counterexample `termination_unproved` quotes. *)
        | first when subject = Decreases ->
          let model =
            List.filter
              (fun (k, _) -> String.length k = 0 || k.[0] <> '$')
              (visible_model (model_of first))
          in
          note
            (Obligation.Skipped
               (Obligation.Not_decreasing (String.concat ", " (List.map render_model_entry model))))
        | first ->
          (* A pass-site obligation ([Callback_domain]) is the one case where
             "G can fail" IS the definite failure: its subject `$cb_x` ranges
             over exactly the expected domain's refinement — that refinement
             is the ONLY assumption about it, by construction — so every model
             the solver finds is an argument the caller is entitled to pass.
             `∀x. dom(x) ⇒ pred(x)` is refuted by one such x; demanding that
             pred fail for ALL of them (the `¬G` discharge below) would let
             `apply(take_n, -3)` through whenever `_ >= 0` merely SOMETIMES
             holds, which is always. *)
          (* …but only when every name the goal mentions is the subject, a
             parameter, or a caller name some user assumption constrains.  A
             substituted element demand (`_ < k`, [~goal_scope_facts]) can
             name a caller variable whose fact was retired or never existed
             (`let k = x; let x = 0; need_lt(ys, k)`): the solver then picks
             `k` freely, and "some `k` refutes it" says nothing about the
             real one.  Such a goal falls through to the `¬G` discharge,
             which only reports a failure no value of `k` can avoid, and is
             otherwise a skip, as a scalar `big(k)` is. *)
          let rec value_names (e : A.expr) : string list =
            match e with
            | A.EVar { A.txt; _ } -> [ txt ]
            (* An application's head names a function or operator, not a value. *)
            | A.EApp (A.EVar _, xs, _) -> List.concat_map value_names xs
            | A.EApp (f, xs, _) -> value_names f @ List.concat_map value_names xs
            | A.ECon (_, xs, _) | A.ETuple (xs, _) | A.EAtom (_, xs, _) -> List.concat_map value_names xs
            | A.EField (r, _, _) | A.EAnnot (r, _, _) -> value_names r
            | _ -> []
          in
          let free_caller_name x =
            (not (is_self x)) && (not (List.mem_assoc x name_pos))
            && not (Hashtbl.mem constrained_names x)
          in
          (* The same holds of the SUBJECT's fact (phase 4): an instantiated
             relational element return `$elem : {_ < n}` with a caller `n`
             nothing constrains says nothing about the real `n`, so
             `sum_small(below(n))` is not a definite failure because the
             solver picked `n = 100`.  The `¬G` discharge still reports one
             no value of `n` avoids (`need_ge(below(n), n)`). *)
          let goal_caller_names =
            if not goal_scope_facts then []
            else
              List.filter (fun x -> (not (is_self x)) && not (List.mem_assoc x name_pos)) (value_names rp.pred)
              @ List.concat_map
                  (fun (own, q) ->
                    List.filter
                      (fun x -> (not (List.mem x own)) && (not (is_self x)) && not (List.mem_assoc x name_pos))
                      (value_names q))
                  subject_facts
          in
          let free_goal_name = List.exists free_caller_name goal_caller_names in
          (* A model that picks a CALLER variable's value is a real
             counterexample only if the query saw every condition on the way
             here: under an untranslated guard (`if small(k)`), a literal arm,
             an earlier arm's failure or a later `cond` arm, `k = 6` may be
             unreachable (review of 8e5c15c48: a correct program reported
             violated; the scalar path, which never takes this shortcut,
             skipped it).  A goal and fact naming no caller variable are
             decided by the contracts alone, as before. *)
          (* Not in stage 2 (reflection design §4.4; phase 4 review): a
             reflected call left unfolded (past its fuel, an undecided guard,
             the budget) is an uninterpreted symbol there, so a model may give
             it any value, and "the goal can fail" is not a definite failure.
             Such a goal takes the `¬G` discharge below, as a scalar does. *)
          let definite =
            match subject, first with
            | (Callback_domain | Element_domain | Callback_codomain), Refine.Refuted _ when !Reflect_state.arm_on -> false
            (* A subject whose own refinement did not translate is
               unconstrained here: `List({Int | _ > 5 && _ == one(0) + 4})`
               with `one` opaque was reported violated at `elem = 0`. *)
            | (Callback_domain | Element_domain | Callback_codomain), Refine.Refuted _ when !scope_fact_dropped -> false
            | (Callback_domain | Element_domain | Callback_codomain), Refine.Refuted _ ->
              (not free_goal_name)
              && (goal_caller_names = []
                  || ((not !path_incomplete)
                      && not (List.exists (fun x -> List.mem x opaque_names) goal_caller_names)))
            | _ -> false
          in
          (match
             if definite then Refine.Verified
             else Refine.discharge ~root ~preamble { vc with Smt.goal = Smt.Not goal }
           with
           | Refine.Verified ->
             note Obligation.Violated;
             (* Name the parameter and callee rather than saying "argument".
                On a call with several arguments, "argument does not satisfy
                `_ != 0`" leaves the reader to work out WHICH one, and the
                predicate's binder is usually the anonymous `_`, so the message
                alone does not identify it. *)
             let param_label =
               match subject, List.nth_opt sg.param_names rp.idx with
               (* An element of a container checked against an element
                  refinement ([Refine_check.check_elements]): the parameter
                  is the synthetic `$elem`, which names nothing the user
                  wrote. *)
               | Argument, Some "$elem" -> Printf.sprintf "an element passed to `%s`" callee
               (* A RELATION obligation on one constructed entry
                  ([Refine_check.check_elements]' [ECon] arm): the
                  parameters are the entry's fields, named in the label. *)
               | Argument, _ when entry_label <> None -> Option.get entry_label
               (* A callback's synthetic parameter (`$cb_arg`, `$cb_arg2`,
                  …) names nothing the user wrote. *)
               | Argument, Some pname when pname <> "" && pname.[0] = '$' ->
                 if List.length sg.param_names = 1 then
                   Printf.sprintf "the argument passed to `%s`" callee
                 else Printf.sprintf "argument %d of `%s`" (rp.idx + 1) callee
               | Argument, Some pname when pname <> "" ->
                 Printf.sprintf "argument `%s` of `%s`" pname callee
               | Argument, _ -> Printf.sprintf "argument %d of `%s`" (rp.idx + 1) callee
               | Bound_expr, _ -> subject_noun
               | Callback_domain, _ ->
                 Printf.sprintf
                   "the expected function type's domain, where `%s` is passed," callee
               | Element_domain, _ ->
                 Printf.sprintf "an element of the container passed as `%s`" callee
               | Callback_codomain, _ ->
                 Printf.sprintf "the return of `%s`, passed where a refined codomain is expected," callee
               | Decreases, _ -> Printf.sprintf "the recursive call to `%s`" callee
               | Lemma_goal, _ when callee = "assert" -> "this static `assert` in a lemma"
               | Lemma_goal, _ -> Printf.sprintf "the lemma `%s`" callee
             in
             (* Point at the offending argument itself. The call span covers the
                whole expression, which on a multi-argument call underlines
                everything and singles out nothing. *)
             (* The author's words for the conjunct(s) this call breaks lead
                the message, and the line under them names the argument and
                exactly those conjuncts.  Without a message the whole
                predicate is quoted, as it always was. *)
             let broken =
               refuted_messages
                 ~refuted:(fun g ->
                   Refine.discharge ~root ~preamble { vc with Smt.goal = Smt.Not g }
                   = Refine.Verified)
                 ~goal rp.pred
             in
             (* What the rest of the diagnostic says, in the reader's names
                (plan 2026-11-02 §F4).  The predicate's binder (`_`, or a
                named `v`) stands for the argument; the reader wrote neither
                at the call.  [failing] is the part of the predicate this call
                breaks; [over_args] reads a predicate at the call's own
                actuals, the other parameters it names (`_ < len(xs)`)
                included, so `if i < len(items)` and never `if _ < len(xs)`. *)
             let arg_opt = match subject with Argument -> List.nth_opt args rp.idx | _ -> None in
             let real_param =
               match List.nth_opt sg.param_names rp.idx with
               | Some p when p <> "" && p.[0] <> '$' && entry_label = None -> Some p
               | _ -> None
             in
             let failing =
               match broken with
               | [] -> rp.pred
               | (p, _) :: rest ->
                 List.fold_left
                   (fun acc (q, _) ->
                     A.EApp (A.EVar { A.txt = "&&"; A.span = A.dummy_span }, [ acc; q ], A.dummy_span))
                   p rest
             in
             let binder_names =
               rp.binder :: "_" :: (match real_param with Some p -> [ p ] | None -> [])
             in
             let over_args (arg : A.expr) (p : A.expr) : A.expr =
               let others =
                 List.concat
                   (List.mapi
                      (fun i pn ->
                        if i = rp.idx || pn = "" || pn.[0] = '$' || List.mem pn binder_names then []
                        else match List.nth_opt args i with Some a -> [ (pn, a) ] | None -> [])
                      sg.param_names)
               in
               subst_params (List.map (fun b -> (b, arg)) binder_names @ others) p
             in
             let over_param (p : A.expr) : A.expr option =
               Option.map
                 (fun pn ->
                   let x = A.EVar { A.txt = pn; A.span = A.dummy_span } in
                   subst_params (List.map (fun b -> (b, x)) binder_names) p)
                 real_param
             in
             (* [pred_str] prints `<predicate>` for a form it cannot spell
                (a record literal read into `v.port >= 1`); such a rendering
                is not shown, the parameter-named or declared one is. *)
             (* …nor is a field read off a record literal (`{ port: 0 }.port`),
                which [pred_str] spells since record literals print as
                written: no one writes that, so the named rendering wins. *)
             let printable (p : A.expr) : string option =
               let t = pred_str p in
               let ph = "<predicate>" and fl = "}." in
               let has ph =
                 let n = String.length ph and m = String.length t in
                 let rec go i = i + n <= m && (String.sub t i n = ph || go (i + 1)) in
                 go 0
               in
               if has ph || has fl then None else Some t
             in
             let at_arg_or_named (a : A.expr) (p : A.expr) : string =
               match printable (over_args a p) with
               | Some t -> t
               | None ->
                 (match Option.bind (over_param p) printable with
                  | Some t -> t
                  | None -> pred_str p)
             in
             (* The argument as written, for quoting; the printer's spelling
                only when the source cannot be read. *)
             let src_text (a : A.expr) : string =
               match March_typecheck.Typecheck_suggest.text_of (arg_span span a) with
               | Some t when t <> "" && not (String.contains t '\n') -> t
               | _ -> pred_str a
             in
             (* A closed argument's value (`0 - 5` is `-5`), when it folds. *)
             let closed_value (a : A.expr) : string option =
               if Witness.free_vars a <> [] then None
               else
                 Witness.uncharged (fun () ->
                     Option.bind (Witness.eval_operand ~lookup:(fun _ -> None) a) Witness.render_value)
             in
             (* The counterexample, as the line "for example, when `k` is
                `-1`": prefer a witness-validated, shrunk, source-syntax
                assignment over the raw model — fall back to the raw one
                whenever anything in the pipeline (an undecodable sort, an
                unevaluable path fact) refuses.  A confirmed assignment is
                also kept for [Refine_check]'s run of the call (§F4's
                "what happens when it runs"). *)
             let example =
               let fallback () = example_of_model ~callee ~subject (model_of first) in
               match arg_opt with
               (* A closed argument (`Array.get(v, -1)`) IS its own example: the
                  message already quotes the call, and the raw model names only
                  solver symbols. *)
               | Some arg when Witness.free_vars arg = [] -> ""
               | Some arg ->
                 (match
                    Witness.confirm_precond ~sc ~path ~pred:rp.pred
                      ~binder:rp.binder ~arg ~model:(model_of first)
                  with
                  | Some entries ->
                    (* The interpreter reproduced this violation: a stage-2
                       proof of it would contradict a real run (I7). *)
                    Reflect_state.confirmed := true;
                    Witness.record_example span entries;
                    (match example_of_entries entries with
                     | Some s -> s
                     | None -> fallback ())
                  | None -> fallback ())
               | None -> fallback ()
             in
             let labels =
               match arg_opt with
               | Some a ->
                 let sp = arg_span span a in
                 let at_arg =
                   if sp = span then []
                   else
                     let msg =
                       match closed_value a, real_param with
                       | Some v, Some pn -> Printf.sprintf "`%s` is `%s` here" pn v
                       | Some v, None -> Printf.sprintf "the argument is `%s` here" v
                       | None, _ ->
                         Printf.sprintf "this argument must satisfy `%s`" (at_arg_or_named a failing)
                     in
                     [ { Err.lbl_span = sp; Err.lbl_message = display_measures msg } ]
                 in
                 (* Where the failing value came from (§F4 point 4): the
                    binding of each name the argument is built from.  A
                    refined one says what it is known to satisfy, which is
                    the refinement to strengthen. *)
                 let from_binding =
                   List.filter_map
                     (fun x ->
                       match List.assoc_opt x binds with
                       | Some bsp
                         when bsp.A.file = span.A.file && bsp.A.start_line > 0
                              && not (span_within bsp span) ->
                         let known =
                           match List.assoc_opt x sc with
                           | Some (b, p, _) ->
                             let xv = A.EVar { A.txt = x; A.span = A.dummy_span } in
                             Printf.sprintf ", where `%s` is known"
                               (pred_str (subst_params [ (b, xv); ("_", xv) ] p))
                           | None -> ""
                         in
                         Some
                           { Err.lbl_span = bsp;
                             Err.lbl_message =
                               display_measures (Printf.sprintf "`%s` comes from here%s" x known) }
                       | _ -> None)
                     (Witness.free_vars a)
                 in
                 (* The branch the call sits on, when its condition names
                    the argument: the value fails BECAUSE of it (`if
                    List.length(ys) == 0 do head(ys) …`).  Only a condition
                    written in the source; a fact the checker derived (a
                    `match` arm's narrowing) has no text of its own. *)
                 let fv = Witness.free_vars a in
                 let from_guard =
                   List.filter_map
                     (fun ((c : A.expr), negated) ->
                       let csp = arg_span A.dummy_span c in
                       if csp = A.dummy_span || csp.A.file <> span.A.file || span_within span csp
                          || not (List.exists (fun x -> List.mem x fv) (Witness.free_vars c))
                       then None
                       else
                         match March_typecheck.Typecheck_suggest.text_of csp with
                         | Some t
                           when t <> "" && not (String.contains t '\n')
                                (* the text is the condition, not a scrutinee a
                                   synthesized `is_None(p)` borrowed its span from *)
                                && (match c with
                                    | A.EApp (A.EVar { A.txt = hd; _ }, _, _) ->
                                      let n = String.length hd and m = String.length t in
                                      let rec has i = i + n <= m && (String.sub t i n = hd || has (i + 1)) in
                                      has 0
                                    | _ -> false) ->
                           Some
                             { Err.lbl_span = csp;
                               Err.lbl_message =
                                 Printf.sprintf "the call is reached only when this is %s"
                                   (if negated then "false" else "true") }
                         | _ -> None)
                     path
                 in
                 at_arg @ from_binding @ from_guard
               | None -> []
             in
             let headline =
               match broken with
               | [] ->
                 Printf.sprintf "%s does not satisfy %s `%s`" param_label obligation_noun
                   (pred_str rp.pred)
               | broken ->
                 Printf.sprintf "%s\n%s does not satisfy %s `%s`"
                   (String.concat "; " (List.map snd broken))
                   param_label obligation_noun
                   (String.concat " && " (List.map (fun (p, _) -> pred_str p) broken))
             in
             let headline = if example = "" then headline else headline ^ "\n" ^ example in
             Err.report errctx
               { Err.severity = Err.Error; span;
                 message = display_measures @@ Printf.sprintf
                   "refinement violation: %s\n%s"
                   headline
                   (match subject with
                    | Argument ->
                      (* The guard is the predicate over the ARGUMENT, not
                         over its binder (`if _ >= 0` is not March); a closed
                         argument (`f(-3)`) can't be guarded at all, so the
                         note says the literal can never satisfy it. *)
                      (match arg_opt with
                       | Some arg when Witness.free_vars arg = [] ->
                         (match over_param failing with
                          | Some named ->
                            Printf.sprintf "note: `%s` can never satisfy `%s`; pass a value that does"
                              (src_text arg) (pred_str named)
                          | None ->
                            (match printable (over_args arg failing) with
                             | Some t -> Printf.sprintf "note: `%s` is never true; pass a value that does" t
                             | None -> "note: this value never satisfies it; pass one that does"))
                       | Some arg when printable (over_args arg rp.pred) = None ->
                         "note: guard the call or pass a value known to satisfy it"
                       | Some arg ->
                         (* The guard around the call itself, as the plan's
                            `if n >= 0 do f(n) else … end`, when the call is
                            one line of source. *)
                         let call_text =
                           match March_typecheck.Typecheck_suggest.text_of span with
                           | Some t when t <> "" && not (String.contains t '\n') -> t
                           | _ -> "…"
                         in
                         (* The guard is code to paste: the measure `len`
                            is not a function, so for a `List.` call spell
                            it as the function that is. *)
                         let code_guard g =
                           if not (String.starts_with ~prefix:"List." call_text) then g
                           else begin
                             let n = String.length g in
                             let buf = Buffer.create (n + 16) in
                             let ident c = match c with
                               | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '.' -> true
                               | _ -> false in
                             let i = ref 0 in
                             while !i < n do
                               if !i + 4 <= n && String.sub g !i 4 = "len("
                                  && (!i = 0 || not (ident g.[!i - 1]))
                               then (Buffer.add_string buf "List.length("; i := !i + 4)
                               else (Buffer.add_char buf g.[!i]; incr i)
                             done;
                             Buffer.contents buf
                           end in
                         Printf.sprintf
                           "note: guard the call (e.g. `if %s do %s else … end`) or pass a value \
                            known to satisfy it"
                           (code_guard (pred_str (over_args arg rp.pred))) call_text
                       | None ->
                         "note: guard the call or pass a value known to satisfy it")
                    | Bound_expr ->
                      "note: a refined annotation on a `let` is CHECKED against the \
                       expression it annotates, not assumed — bind a value that satisfies \
                       it, or weaken the annotation"
                    | Callback_domain ->
                      Printf.sprintf
                        "note: a function is passed where a function type is expected only \
                         if that type's domain implies the function's own parameter \
                         refinement for EVERY value — refine the expected domain so it \
                         implies `%s`, or weaken the passed function's refinement"
                        (pred_str rp.pred)
                    | Element_domain ->
                      Printf.sprintf
                        "note: a container flows into a position expecting `%s` of every \
                         element only if its own element refinement implies it — refine \
                         the container's declared element type, or weaken the expected one"
                        (pred_str rp.pred)
                    | Decreases -> ""
                    | Lemma_goal ->
                      "note: a lemma's theorem must hold on every path of its body; this \
                       one is false on the path above"
                    | Callback_codomain ->
                      Printf.sprintf
                        "note: a function is passed where its result must satisfy `%s` only \
                         if its own proved return refinement implies that — declare and \
                         prove one on the passed function, or weaken the expected codomain"
                        (pred_str rp.pred));
                 labels; notes = []; code = Err.Code.refinement_violated; fix = None }
           | _ ->
             (* [!self_symbol] is what the CHECK runs against — see
                [mark_self]'s comment above [resolve_var].  [self_source_name]
                is what the MESSAGE prints — see its own comment.  Two
                different strings, on purpose: printing the symbol
                (`len$ys`) instead of the source name (`ys`) was round 3's
                review finding — a symbol that appears nowhere in the user's
                program, sent them looking for something that does not
                exist.

                [vc_for_diagnose], NOT [vc]: the unconstrained check must see
                only USER-derived assumptions, never the encoder's own
                well-formedness axioms about its own representation — see
                [user_assumptions]'s comment above.  [Refine.discharge]
                already ran against the real [vc] (full assumption set,
                correctly) before this arm is ever reached; only the
                DIAGNOSIS, not the proof attempt, uses the narrowed one. *)
             let vc_for_diagnose = { vc with Smt.assumptions = user_assumptions } in
             (* Before filing a skip: try to PROMOTE this to a demonstrated
                failure.  A model consistent with everything the checker knows
                may still describe an unreachable state — the assumption set is
                an over-approximation, and the missing fact is by definition
                not in it (`List.last`'s `t = Nil` is the worked example).  So
                this does not TRUST the model: it uses it to propose arguments
                for the ENCLOSING function, runs that function from its entry,
                and promotes only on an observed panic that repairing the
                subject removes.  Reachability is demonstrated, never assumed.

                [Bound_expr] is excluded: there is no callee whose requirement
                the enclosing function could be propagating, so the sentence
                below would not be true of it.

                So is anything at a STDLIB span.  Those diagnostics are filtered
                out of the printed stream, so promoting there is all cost and no
                message: `--refine-report` would grow a `violated` count with no
                diagnostic anywhere to explain it (measured: four true-but-mute
                promotions in `stdlib/stats.march`, and +0.12s on a cold
                `--check` of a three-line program, spent executing stdlib
                functions to produce warnings nobody is shown).  Declining falls
                straight through to the Task 1/2 reason chain, which is where
                those obligations already were.  [is_stdlib_source_file] is the
                same predicate the measure-alias gates use — an identity
                supplied by the caller, never a path pattern; see its comment in
                [Refine_encode]. *)
             (match subject, !enclosing_fn, model_of first with
              | Lemma_goal, Some fd, (_ :: _ as model)
                when callee = fd.A.fn_name.A.txt && List.mem "lemma" fd.A.fn_attrs ->
                let declaration = (fd.A.fn_name.A.span, callee) in
                let witness =
                  match Hashtbl.find_opt lemma_refuted declaration with
                  | Some (site, at) -> if site = span then Some at else None
                  | None ->
                    let witness = !lemma_counterexample fd model in
                    Option.iter (fun at -> Hashtbl.replace lemma_refuted declaration (span, at)) witness;
                    witness
                in
                replay := witness
              | _ -> ());
             let promoted =
               match subject, !enclosing_fn, model_of first with
               | _ when is_stdlib_source_file span.A.file -> None
               | Argument, Some fd, (_ :: _ as model) ->
                 Option.map
                   (fun r -> (fd, r))
                   (Witness.confirm_precond_reachable ~fn:fd ~pred:rp.pred
                      ~binder:rp.binder ~arg:self_actual ~model)
               | _ -> None
             in
             (match promoted with
              | Some (fd, (wargs, panic_msg)) ->
                (* The ledger records a DECIDED verdict, not a skip: a failure
                   that was executed and observed is not an incompleteness, and
                   `--refine-report` must not count it as one.  [note]'s
                   `@[trusted]` and `cap verified` branches both key on
                   [Skipped], so a promotion flows through neither — the
                   severity choice below is the only report, made exactly
                   once. *)
                (* Rendered in source syntax: the reader has to be able to
                   paste the call back into their program. *)
                let call =
                  match Witness.render_call fd.A.fn_name.A.txt wargs with
                  | Some c -> c
                  | None -> "this call"
                in
                replay := Some (Printf.sprintf "%s panics: %s" call panic_msg);
                note Obligation.Violated;
                (* What is DEMONSTRATED is that the enclosing function panics
                   on an input violating the callee's requirement, and that
                   repairing that input removes the panic — NOT that the callee
                   raised the panic.  [Eval_error] carries no identity, so that
                   stronger claim is not available; do not reword this into
                   "the call to `%s` panics".  Hard-wrapped near 78 columns:
                   the renderer does not reflow. *)
                let text =
                  Printf.sprintf
                    "`%s` propagates a requirement it doesn't declare.\n\n\
                     `%s` requires  %s\n\
                     but %s panics — \"%s\""
                    fd.A.fn_name.A.txt callee (pred_str rp.pred) call panic_msg
                in
                (* Warning by default: "propagates an undeclared requirement"
                   is a design choice a user is allowed to make, and nearly
                   every unrefined wrapper around a panicking function is in
                   that category.  `cap verified` is the established opt-in for
                   turning unverifiable obligations into errors. *)
                let text = display_measures text in
                if !strict_verified then Err.error ~code:Err.Code.undeclared_requirement errctx ~span text
                else Err.warning ~code:Err.Code.undeclared_requirement errctx ~span text;
                (* Record the site for the post-walk suggestion pass.  The
                   qualified name is resolved HERE, while [Witness]'s module
                   snapshot still describes the program (a probe re-walk swaps
                   it for a hypothesis tree), and declining when it is
                   ambiguous costs only the help block, never the finding. *)
                (match Witness.qualified_fn_name fd with
                 | Some q -> promoted_sites := (span, q, fd) :: !promoted_sites
                 | None -> ())
              | None ->
               (* [Partial_conjunct]: the goal is a top-level conjunction and the
                  whole-goal discharge above failed both ways.  Flatten the
                  goal's `&&` spine, pair each SMT conjunct with the source
                  fragment it came from, and discharge each SEPARATELY against
                  the FULL assumption set — [vc], the same one the whole-goal
                  proof attempt above used, not [vc_for_diagnose]'s narrowed
                  one, since this is a real proof attempt per conjunct, not a
                  diagnosis.  Only meaningful when the two spines line up in
                  length: if reflection reassociated or dropped a conjunct the
                  pairing is wrong, and quoting the user a fragment that does
                  not correspond to the conjunct tested is worse than the vague
                  message. *)
               let goal_parts = smt_conjuncts goal and pred_parts = pred_conjuncts rp.pred in
               let partial =
                 if List.length goal_parts < 2
                    || List.length goal_parts <> List.length pred_parts
                 then None
                 else
                   let judged =
                     List.map2
                       (fun g p ->
                         let holds =
                           Refine.discharge ~root ~preamble { vc with Smt.goal = g }
                           = Refine.Verified
                         in
                         (holds, p))
                       goal_parts pred_parts
                   in
                   let held =
                     List.filter_map (fun (h, p) -> if h then Some (pred_str p) else None) judged
                   and missing =
                     List.filter_map (fun (h, p) -> if h then None else Some (pred_str p)) judged
                   and messages =
                     List.filter_map
                       (fun (h, p) -> if h then None else March_ast.Refine_msg.message_for p)
                       judged
                   in
                   (* Every conjunct failing is not "partial" — it is whatever
                      the syntactic diagnosis says. *)
                   if held = [] || missing = [] then None
                   else Some (Obligation.Partial_conjunct { held; missing; messages })
               in
               note
                 (Obligation.Skipped
                    (match partial with
                     | Some r -> r
                     | None ->
                       (match
                          Undecided.diagnose ~subject_sym:!self_symbol
                            ~subject_name:self_source_name vc_for_diagnose
                        with
                        | Some r -> r
                        | None -> Obligation.Solver_undecided)))))))


(* Reflection's two-stage discharge (specs/2026-10-29-refinement-reflection-
   design.md §4.4) around every precondition-shaped obligation: stage 1 is
   [check_call_stage] exactly as it always ran; [Reflect_stage.two_stage]
   decides whether a stage-2 run (reflected calls translated, unfoldings
   added) replaces it.  [verdict_out] is filled from the stage that stands. *)
let () =
  Reflect_stage.register (fun () -> let v = !ret_ctr in fun () -> ret_ctr := v);
  Reflect_stage.register (fun () -> let v = !unverified_hinted in fun () -> unverified_hinted := v);
  Reflect_stage.register (fun () -> let v = !promoted_sites in fun () -> promoted_sites := v);
  Reflect_stage.register (fun () -> let v = !Witness.wall_budget in fun () -> Witness.wall_budget := v)

let check_call (cx : call_ctx) ~span ~(callee : string) ?(subject = Argument)
    ?(kind = Obligation.Precondition)
    ?(goal_scope_facts = false) ?(entry_label : string option)
    ?(verdict_out : Obligation.verdict option ref option)
    (sg : fn_sig) (args : A.expr list) (rp : rparam) : unit =
  let out =
    Reflect_stage.two_stage ~errctx:cx.errctx (fun () ->
        let vo = ref None in
        check_call_stage cx ~span ~callee ~subject ~kind ~goal_scope_facts ?entry_label ~verdict_out:vo sg
          args rp;
        !vo)
  in
  match verdict_out, out with
  | Some r, Some v -> r := Some v
  | _ -> ()
