(* Obligation ledger for the refinement checker.
   March reports a violation only when a predicate can NEVER hold; every other
   outcome is silence.  That makes silence ambiguous between "proved", "skipped
   because the checker could not reflect it", and "the solver did not decide" —
   and that ambiguity is not cosmetic: `{List(a) | len(_) > 0}` shipped
   enforcing nothing while the suite stayed green, because a contract that
   checks nothing and a contract that passes look identical from outside.
   Every obligation now leaves a record, so the outcome is countable. *)

type reason =
  (* The rule between this reason and [Unreflectable_subject]: the SUBJECT is
     tried first: a call's actual argument, or a postcondition's own return
     expression. Only once the subject reflects fine does a further
     failure blame the predicate. So [Unreflectable_predicate] fires when the
     self binder (or the postcondition's return expression) reflected but some
     other sub-expression of the predicate did not; it names that innermost
     failing leaf, via [smt_of_r] at the two goal sites that reflect through it
     (`refine_call.ml`, `refine_post.ml:406`). Payload discipline follows
     [Alias_withdrawn]/[Unreflectable_subject]: the failing sub-expression,
     rendered by [pred_str], rides in [reason_detail] only; [reason_name]
     stays payload-free so `--refine-report` groups every
     unreflectable-predicate skip into one bucket instead of one per distinct
     sub-expression.  The optional second field is a sentence saying WHY
     that leaf did not translate, when the reflector knows a reason more
     specific than "it has no translation" — today only a `/`/`%` outside
     the truncation-safe fragment ([Refine_scope.division_outside_fragment_hint]). *)
  | Unreflectable_predicate of string * string option
  (* The SUBJECT did not reflect: a call's actual argument, or a
     postcondition's own return expression, whichever is being checked. Filed
     before the predicate is ever reached, so a subject failure never gets
     misattributed to a predicate that would have translated fine. The
     payload is the WHOLE noun phrase [reason_detail] prints (e.g.
     "the argument `lane(1)`" at a call site, "the return expression `g()`"
     at a postcondition site), not just the subject's own spelling, because
     a call's actual and a postcondition's return expression need different
     nouns and one payload site cannot know which noun the other needs.
     Each filing site renders its own noun via [pred_str], following
     [Alias_withdrawn]'s payload discipline: the rendered phrase rides in
     [reason_detail] only; [reason_name] stays payload-free so
     `--refine-report` groups every failed-subject skip into one bucket
     instead of one per distinct subject. *)
  | Unreflectable_subject of string
  | Actor_effect_unproved of string
  | Sort_conflict            (* a symbol would have been declared at two sorts *)
  | Float_sort_gate          (* the float/formula wellsortedness gate rejected it *)
  | Solver_undecided         (* neither goal nor its negation was Verified *)
  (* A measure ALIAS that the guard relied on was withdrawn, because this
     compilation unit binds the spelling carried here.  Strictly a refinement
     of [Solver_undecided]: the VC was built and the solver ran, it just had no
     fact connecting the guard to the measure.  It exists because the two are
     not the same message to a USER — "the solver proved neither the predicate
     nor its negation" points at Z3 and at the predicate, and every remedy that
     text offers ("guard the call", "rewrite the predicate") is one the author
     already applied.  The cause is a name-shadowing decision made elsewhere in
     the unit, possibly in another file entirely, and only naming it is
     actionable.  See [Refine_check.withdrawals] for when a skip is attributed
     here — deliberately narrowly, since a WRONG attribution is worse than a
     vague one.

     NOTE for anyone changing how reports GROUP skips: this is the first reason
     carrying a payload, so two withdrawn spellings in one unit are two
     distinct keys and print as two `alias-withdrawn` lines.  Cosmetic — the
     headline totals are unaffected — but the fix would have to touch TWO
     places, because [summary] below is used only by the tests: bin/main.ml's
     [print_refine_report] keeps its own `Hashtbl` keyed on the whole reason. *)
  | Alias_withdrawn of string
  (* Refinements of [Solver_undecided], split out because they are different
     pieces of advice.  The residual keeps the old constructor: a reason we
     cannot name must not be dressed up as one we can.

     Payload discipline follows [Alias_withdrawn]: the NAME rides in the
     detail, not the slug, so `--refine-report` groups all unconstrained
     subjects into one bucket instead of one bucket per variable.

     [Nonlinear_goal] was cut before it first shipped, because [smt_of] then
     never produced [Smt.Mul] for two non-literal operands — such a predicate
     failed earlier as [Unreflectable_predicate], so the diagnosis was dead
     code with no reachable fixture.  Since 2026-09-16 the predicate
     translator reflects general multiplication (see [Refine_scope.smt_of]'s
     `*` arm), so the variant is reachable and carries its own advice: z3 is
     INCOMPLETE on non-linear integer arithmetic, so "the solver proved
     neither the predicate nor its negation" is not a fact about the guard
     the author wrote, and every remedy [Solver_undecided] offers (guard the
     call, rewrite the predicate) may be one they already applied.  Naming
     the non-linearity is the only actionable part. *)
  | Unconstrained_subject of string  (* the subject appears in no assumption *)
  (* A bare actor-message constructor whose name another actor's handler or a
     variant shares, built where the typechecker recorded no type, so which
     handler's contract it must meet is unknown.  Payload: the message name. *)
  | Message_unresolved of string
  | Nonlinear_goal                   (* the goal multiplies two non-literal terms *)
  | Opaque_application of string     (* goal names an undeclared function symbol *)
  (* The goal is a top-level conjunction and the per-conjunct discharge (over
     the SAME assumption set as the whole-goal proof attempt — no new facts,
     no precision change) proved some conjuncts and not others.  This is the
     costliest diagnosis to compute (one extra [Refine.discharge] per
     conjunct) and the highest-value one to report: a `List.nth`-shaped
     bounds contract with the lower bound guarded and the upper bound not is
     exactly "the solver proved neither the predicate nor its negation", and
     that sentence gives the reader no way to tell their guard partially
     worked.
     Payload is rendered SOURCE syntax, not SMT: it goes straight into user
     text.  Both lists are kept because "`i >= 0` holds" and "`i < len(xs)`
     does not" are both load-bearing — the first tells the reader their guard
     worked and stops them rewriting it. *)
  | Partial_conjunct of { held : string list; missing : string list; messages : string list }
      (** [messages]: what the predicate's author wrote for the [missing]
          conjuncts, in order, for those that carry one
          ([March_ast.Refine_msg]). *)
  (* An element obligation on a polymorphic call's result (`sum_pos(List.map(ys,
     f))`), discharged by checking every way a value of the demanded type
     variable can ENTER the callee (2026-09-18 plan, Phase 3): at least one of
     those sources was not proved to meet the demanded refinement.  Payload is
     the user-facing account of which one, and, when a source was refuted
     outright, what can go wrong there — rendered in the detail, not the slug,
     like [Unconstrained_subject].  Never a violation: whether the failing
     source ever runs depends on the caller's data (`List.map([], f)` is
     fine). *)
  | Parametric_source_unproved of string
  (* The same discharge for a type variable a callback also CONSUMES (an
     accumulator: `fold_left`'s `b`, design 2026-10-18 fold-accumulator
     invariants §3.4), split by which half failed.  [Accumulator_base_unproved]:
     a value the accumulator starts from (the initial value, or the elements
     of a `reduce`) was not proved to meet the demand.
     [Accumulator_step_unproved]: the callback, assuming the demand of every
     parameter typed with the variable, was not proved to return a value
     meeting it (or the rule declined that callback; the payload says why).
     Never a violation: a failing base can be harmless on a non-empty list, a
     failing step harmless on an empty one, and a true property need not be
     inductive (§3.5).  Payload is the rendered account. *)
  | Accumulator_base_unproved of string
  | Accumulator_step_unproved of string
  (* The solver REFUTED the goal on some path (its negation was valid under
     the facts the checker built), but no concrete input could be found that
     makes the function actually return a value violating the predicate.  A
     refutation is only as sound as the VC encoding it was drawn from, so an
     unconfirmed one is not reported: [Violated] is reserved for a failure the
     interpreter reproduced, which is also what gets an error.  Filed by Tier 2
     ([Refine_post.check_post_induction]), whose refutations carry no
     diagnostic of their own. *)
  | Refuted_unconfirmed
  (* A TERMINATION obligation ([Termination]) the solver did not prove: the
     recursive call is not shown to decrease the metric (termination design
     §3.4).  The payload is the counterexample the solver gave, rendered
     (`n = -1`), or "" when it gave none.  Never a [Violated]: recursion not
     shown to decrease is not a runtime contract failure. *)
  | Not_decreasing of string
  (* A call to a combinator with an abstract refinement (design 2026-09-20
     §3.3): the predicate instantiated from the passed lambda does not imply
     the demand.  Never a violation — whether a weaker predicate ever admits a
     bad element depends on the caller's data (`filter([], …)` is fine).
     Payload names the lambda and the demand, rendered in the detail. *)
  | Abstract_too_weak of string
  (* The abstract refinement could not be instantiated at this call: an
     opaque or named callable (named functions are phase 3), a lambda
     mentioning another name, or a callee whose own body is not proved to
     return elements satisfying it (§3.1).  Payload says which. *)
  | Abstract_uninstantiated of string
  (* Reflection (specs/2026-10-29-refinement-reflection-design.md §3.9, D15):
     stage 2 of the two-stage discharge ran and did not prove the goal.
     [Reflect_fuel]: its query held a reflected call that unfolding PRODUCED
     and did not unfold in turn (single unfolding, D12); the payload names
     its function.  [Reflect_budget]: the query had more reflected calls than
     the per-query cap of unfoldings (32), so some were dropped.  Budget takes
     precedence over fuel. *)
  | Reflect_fuel of string
  | Reflect_budget

(* [Trusted]: the obligation was [Skipped] for some ordinary reason, but the
   enclosing function carries `@[trusted]`, so under `cap verified` it is
   accepted as an ASSERTION rather than escalated to an error.  This is a
   deliberate soundness hole and therefore its own verdict, never folded into
   [Proved] — a reader of `--refine-report` must be able to tell how much of a
   module's "verification" is actually a trusted assertion.  It can only ever
   replace a [Skipped _]: a [Violated] is a DECIDED failure, not an
   incompleteness to wave through, so [Trusted] must never be produced from
   one.

   [Violated] covers two shapes, both decided and both reported at the call
   site.  The original one is "the solver proved the predicate can NEVER hold"
   — a bug in the annotation.  The second, added with the call-site promotion
   (design doc §2), is "SOME input demonstrably fails": the enclosing
   function was executed on decoded arguments and observed to panic, and to
   return once the offending argument was repaired.  The two are not the same
   strength of claim, and a future report that wants to distinguish them will
   need a third verdict rather than a payload — but neither is a skip, and
   `--refine-report` must not count either as an incompleteness, which is what
   sharing the constructor buys. *)
type verdict = Proved | Violated | Trusted | Skipped of reason

(* [Precondition]: an argument checked against a callee's declared param
   refinement (or a bound expression against a `let` annotation) — [callee]
   names the callee/annotation site.  [Postcondition]: a function's own
   return value checked against its declared return refinement — [callee]
   carries the FUNCTION's own name, since there is no separate callee to
   name.  [Division]: a `cap no_panic` divisor checked non-zero by
   [Division_safety] — [callee] names the DIVISOR variable, since the
   obligation belongs to a `/` rather than to any function.

   [Division] is its own kind rather than a [Precondition] with a synthetic
   callee because both `cap verified` escalation and `--refine-report` branch
   on kind; folding it into [Precondition] would silently change what those
   two do for every module that already contains a division.

   [Termination]: a recursive call's metric checked to decrease (termination
   design §3.4), [callee] naming the CALLED function.  Its own kind for the
   [Division] reason verbatim: `cap verified` escalates only the termination
   obligations of an annotated function (decision D2), and folding them into
   [Precondition] would change both consumers for every recursive module.

   [Overflow]: a `cap no_panic` Int `+ - *` or negation checked to stay in
   [-2^62, 2^62) by [Overflow_safety]; [callee] names the operator.  Its own
   kind for the same reason as [Division]. *)
type kind = Precondition | Postcondition | Division | Termination | Overflow | Assertion

type t =
  { span : March_ast.Ast.span
  ; callee : string
  ; predicate : string
  ; verdict : verdict
  ; kind : kind
  ; inst : string option
    (* The predicate re-spelled in the CALLER's scope (formals replaced by the
       call's actuals) when every free formal maps to an actual that is a plain
       variable or a literal; [None] otherwise.  Record-only: no verdict reads
       it.  Inference mines it as a candidate for the caller's own parameter
       (design 2026-10-20 §1.3, "demand transport"). *)
  }

let log : t list ref = ref []

(* ── Per-call-site index ───────────────────────────────────────────────────
   The ledger above answers "how many obligations of each verdict does this
   module have"; [by_span] answers "what did the checker conclude about THIS
   site".  A later pass that wants to admit a call because its precondition
   was actually discharged — rather than banning it by name — needs the second
   question, and there was no way to ask it.

   It is populated HERE, in [record], on purpose: [record] is the single point
   every verdict in this subsystem already passes through (four call sites
   today — [Refine_check]'s precondition [note], its postcondition [note], its
   match-tail postcondition, and [Division_safety]), so the index cannot go
   partially stale as those paths change, and it cannot disagree with what
   `--refine-report` prints because it holds the very same records.  Deriving
   a verdict any other way would be a second discharge path, free to drift
   from the real one.

   Keyed on the obligation's own [span], which for a precondition is the span
   [Refine_check.visit] hands [check_call] as [~span] — the CALL EXPRESSION's
   span, i.e. the [sp] of [A.EApp (_, _, sp)].  A consumer must key on the
   same thing; the callee NAME's span is a different span and would silently
   never match. *)
let by_span : (March_ast.Ast.span, t list) Hashtbl.t = Hashtbl.create 64

(* Cleared with the ledger, so the index's lifetime is exactly one module —
   [Refine_check.check_module] calls [reset] at its top.  Leaking an entry
   across modules would let a later module read a `Proved` that was never
   established for it, which is strictly worse than reading nothing. *)
(* Reflection §2.4: the definitions a stage-2 proof used (its unsat core,
   mapped from assumption literals to function names), by obligation.  Filled
   by [record] from [March_refine.Refine.last_core], which the proving
   discharge just set; printed as the `uses:` column of
   `--refine-report-sites=all`. *)
let uses_tbl : (March_ast.Ast.span * string * string, string list) Hashtbl.t = Hashtbl.create 16

type proof_detail =
  { subject : March_ast.Ast.span option; facts : string list;
    queries : March_refine.Refine.proof_query list; replay : string option }

module Proof_details = Hashtbl.Make (struct
  type nonrec t = t
  let equal a b = a == b
  let hash = Hashtbl.hash
end)

let proof_details = ref (Proof_details.create 32)
let proof_detail o = Proof_details.find_opt !proof_details o

let carry_proof_detail ?retry original replacement =
  match proof_detail original, Option.bind retry proof_detail with
  | Some first, Some second ->
    Proof_details.replace !proof_details replacement
      { first with queries = first.queries @ second.queries;
                   replay = (match first.replay with Some _ as r -> r | None -> second.replay) }
  | Some detail, None | None, Some detail -> Proof_details.replace !proof_details replacement detail
  | None, None -> ()

let reset () = log := []; Hashtbl.reset by_span; Hashtbl.reset uses_tbl; Proof_details.clear !proof_details

(* Run [f] against a SCRATCH ledger+index, then put the real ones back.

   The suggestion probes ([Precond_infer]/[Postcond_infer]) work by calling
   [reset] and re-walking a HYPOTHESIS module — the user's program with a
   speculative contract spliced in — and reading the resulting counts back.
   That is fine for the ledger, which they only ever consult through
   [count_debt].  It was NOT fine for [by_span]: the printers run in the middle
   of the pipeline, so anything downstream that keys on a call site read the
   last hypothesis's verdicts as if they were the real program's.  That was
   live: `--refine-suggest-all` flipped `cap no_panic` in BOTH directions — a
   provably-unguarded `List.tail` compiled clean, and a correctly-guarded one
   errored.

   The pipeline order was fixed too (the consumers now run before the
   printers), but ordering alone is a rule nobody can see: the next consumer of
   [by_span] added after the printers would silently inherit the same bug.
   This makes the probes non-destructive instead, so the invariant is enforced
   where it is violated rather than by remote convention.

   [Hashtbl.copy] is a shallow copy, which is exactly right — the values are
   immutable [t list]s, and [record] replaces bindings rather than mutating
   them. *)
let with_scratch (f : unit -> 'a) : 'a =
  let saved_log = !log in
  let saved_index = Hashtbl.copy by_span in
  let saved_details = !proof_details in
  if !March_refine.Solver.proof_diagnostics then proof_details := Proof_details.create 16;
  let restore () =
    log := saved_log;
    proof_details := saved_details;
    Hashtbl.reset by_span;
    Hashtbl.iter (fun k v -> Hashtbl.replace by_span k v) saved_index
  in
  match f () with
  | v -> restore (); v
  | exception e -> restore (); raise e

let uses_key (o : t) = (o.span, o.callee, o.predicate)

let uses_of (o : t) : string list = Option.value ~default:[] (Hashtbl.find_opt uses_tbl (uses_key o))

let set_uses (o : t) (u : string list) : unit = if u <> [] then Hashtbl.replace uses_tbl (uses_key o) u

let record ?detail (o : t) : unit =
  Option.iter (Proof_details.replace !proof_details o) detail;
  (if o.verdict = Proved then
     let names lits = List.filter_map Reflect_state.literal_function lits |> List.sort_uniq compare in
     match names !March_refine.Refine.last_core with
     | _ :: _ as used -> set_uses o used
     (* The core named no unfolding (congruence alone, I8): the definitions
        THIS query unfolded, not every one the stage-2 run unfolded (todo
        2026-10-31-reflection-encoder-gaps, "`uses:` over-approximation"). *)
     | [] ->
       (* Declared names keep their SMT-LIB `|…|` quoting; a core is read back
          unquoted. *)
       let unquote l =
         let n = String.length l in
         if n >= 2 && l.[0] = '|' && l.[n - 1] = '|' then String.sub l 1 (n - 2) else l
       in
       set_uses o (names (List.map unquote !March_refine.Refine.last_assumed)));
  log := o :: !log;
  Hashtbl.replace by_span o.span (o :: Option.value ~default:[] (Hashtbl.find_opt by_span o.span))

let all () : t list = List.rev !log

let since saved =
  let rec collect acc entries =
    if entries == saved then acc
    else match entries with
      | o :: rest -> collect (o :: acc) rest
      | [] -> []
  in
  collect [] !log

(* Undo every [record] since the ledger was [saved] (a physical suffix of it):
   the two-stage discharge (reflection §4.4) runs an obligation twice and
   keeps one stage's records.  Each removed record is the head of its span's
   index entry, since records are pushed in order.  Returns the removed
   records oldest first.  [uses_tbl] is left alone: the caller decides whose
   `uses:` survive. *)
let rollback_to (saved : t list) : t list =
  let removed = ref [] in
  while !log != saved && !log <> [] do
    match !log with
    | o :: rest ->
      log := rest;
      removed := o :: !removed;
      (match Hashtbl.find_opt by_span o.span with
       | Some (x :: xs) when x == o -> if xs = [] then Hashtbl.remove by_span o.span else Hashtbl.replace by_span o.span xs
       | _ -> ())
    | [] -> ()
  done;
  !removed

(* Every obligation recorded at [span], in the order they were recorded.  One
   call site can raise several — one per refined parameter — so this is a list,
   not an option, and a consumer must decide about ALL of them. *)
let obligations_at (span : March_ast.Ast.span) : t list =
  List.rev (Option.value ~default:[] (Hashtbl.find_opt by_span span))

(* The WEAKEST verdict recorded at [span], or [None] when no obligation was
   raised there at all.

   Weakest, never first-wins: a call whose first parameter proved and whose
   second was skipped has not been proved safe, and a consumer folding this
   the optimistic way would admit exactly the calls it must not.  [None] means
   "the checker said nothing about this site" — an unrefined call, or one the
   walk never reached — and must NOT be read as either a proof or a failure;
   it is the absence of information. *)
let verdict_at (span : March_ast.Ast.span) : verdict option =
  let rank = function
    | Violated -> 0
    | Skipped _ -> 1
    | Trusted -> 2
    | Proved -> 3
  in
  List.fold_left
    (fun acc (o : t) ->
      match acc with
      | Some v when rank v <= rank o.verdict -> acc
      | _ -> Some o.verdict)
    None (obligations_at span)

(* Slug for a verdict, mirroring [reason_name]'s role for a skip's reason.
   Exists so a consumer (and a test) can name a verdict without re-matching
   this type's constructors, which would break every time one is added. *)
let verdict_name = function
  | Proved -> "proved"
  | Violated -> "violated"
  | Trusted -> "trusted"
  | Skipped _ -> "skipped"

(* Slug for a kind, for `march facts --obligations`. *)
let kind_name = function
  | Precondition -> "precondition"
  | Postcondition -> "postcondition"
  | Division -> "division"
  | Termination -> "termination"
  | Overflow -> "overflow"
  | Assertion -> "assertion"

let reason_name = function
  | Unreflectable_predicate _ -> "unreflectable-predicate"
  | Unreflectable_subject _ -> "unreflectable-subject"
  | Actor_effect_unproved _ -> "actor-effect-unproved"
  | Sort_conflict -> "sort-conflict"
  | Float_sort_gate -> "float-sort-gate"
  | Solver_undecided -> "solver-undecided"
  (* The spelling is deliberately NOT interpolated into the slug: `--refine-report`
     groups skips by reason, and a per-spelling slug would split one cause into
     as many buckets as there are names.  The spelling belongs in the detail. *)
  | Alias_withdrawn _ -> "alias-withdrawn"
  | Unconstrained_subject _ -> "unconstrained-subject"
  | Message_unresolved _ -> "message-unresolved"
  | Nonlinear_goal -> "nonlinear-goal"
  | Opaque_application _ -> "opaque-application"
  | Partial_conjunct _ -> "partial-conjunct"
  | Parametric_source_unproved _ -> "parametric-source-unproved"
  | Accumulator_base_unproved _ -> "accumulator-base-unproved"
  | Accumulator_step_unproved _ -> "accumulator-step-unproved"
  | Refuted_unconfirmed -> "refuted-unconfirmed"
  | Not_decreasing _ -> "not-decreasing"
  | Abstract_too_weak _ -> "abstract-refinement-too-weak"
  | Abstract_uninstantiated _ -> "abstract-refinement-uninstantiated"
  | Reflect_fuel _ -> "reflect-fuel"
  | Reflect_budget -> "reflect-budget"

(* One clause of plain English per reason, for the `cap verified` error text.
   [reason_name] alone is a debug-report slug; once a reason reaches a USER it
   has to say what actually happened, and it must not over-claim — which is why
   [Unreflectable_subject] exists as its own reason at all.  The two used to be
   one: a record-typed argument whose ACTUAL could not be reflected was filed
   under "unreflectable predicate", so a user with a perfectly ordinary
   predicate would have been told to rewrite it and sent chasing the wrong
   thing.  Nothing but a debug count depended on the conflation. *)
let reason_detail = function
  | Actor_effect_unproved why -> why
  | Unreflectable_predicate (sub, None) ->
    Printf.sprintf "the predicate's `%s` has no SMT translation" sub
  | Unreflectable_predicate (sub, Some why) ->
    Printf.sprintf "the predicate's `%s` has no SMT translation: %s" sub why
  | Unreflectable_subject phrase ->
    Printf.sprintf "%s could not be translated to SMT, so no goal was built" phrase
  | Sort_conflict -> "reflecting it would declare one symbol at two different sorts"
  | Float_sort_gate -> "the float wellsortedness gate rejected the formula"
  | Solver_undecided -> (
    if March_refine.Refine.solver_unusable () then
      "the solver could not be run (see the solver_unavailable warning)"
    else "the solver proved neither the predicate nor its negation")
  | Alias_withdrawn spelling ->
    Printf.sprintf
      "the guard uses `%s`, but this compilation unit also BINDS that name, so \
       the checker withdrew its built-in measure meaning and the guard proved \
       nothing"
      spelling
  | Unconstrained_subject name ->
    Printf.sprintf "no fact the checker derived constrains `%s`" name
  | Message_unresolved name ->
    Printf.sprintf
      "`%s` is a message of more than one actor (or also a variant), and no \
       type was recorded here to say which; qualify it as `<Actor>.%s`"
      name name
  | Nonlinear_goal ->
    "the goal multiplies two non-constant terms, and the solver is incomplete \
     on non-linear integer arithmetic"
  | Opaque_application name ->
    Printf.sprintf
      "the checker has no meaning for `%s`, so it cannot reason through it" name
  | Partial_conjunct { held; missing; messages } ->
    Printf.sprintf "%s established here; %s not%s"
      (String.concat " and " (List.map (Printf.sprintf "`%s`") held))
      (String.concat " and " (List.map (Printf.sprintf "`%s`") missing))
      (match messages with [] -> "" | ms -> ": " ^ String.concat "; " ms)
  | Parametric_source_unproved what -> what
  | Accumulator_base_unproved what -> what
  | Accumulator_step_unproved what -> what
  | Refuted_unconfirmed ->
    "the solver refuted the predicate on some path, but no concrete input was \
     found on which the function returns a value violating it"
  | Not_decreasing "" -> "the recursive call is not shown to decrease the metric"
  | Not_decreasing cx -> Printf.sprintf "the recursive call is not shown to decrease the metric: e.g. %s" cx
  | Abstract_too_weak what -> what
  | Abstract_uninstantiated what -> what
  | Reflect_fuel f ->
    Printf.sprintf
      "the proof may need more unfolding of `%s`; add a lemma call or `assert`, or raise \
       `@[reflect(fuel: N)]`"
      f
  | Reflect_budget ->
    "the query has more reflected calls than the checker unfolds in one query (32); split the \
     predicate or add an `assert`"

(* Deliberately still a 3-tuple: (proved, violated, skips-by-reason).  Every
   existing caller destructures it that way, and [Trusted] does not belong in
   any of those three buckets — it is neither a proof nor a skip nor a
   violation.  Its own count is queried directly off [all ()] (see
   bin/main.ml's [print_refine_report], which keeps its own tally).

   The skip bucket is keyed on [reason_name] (a payload-free string), NOT the
   raw [reason]: [Alias_withdrawn] and [Unconstrained_subject] both carry a
   NAME in their payload, so keying on the variant itself splits one cause
   into one bucket per distinct name — exactly the bug this comment used to
   predict and dismiss as cosmetic for [Alias_withdrawn] alone.  It is not
   cosmetic for [Unconstrained_subject], the far more common cause, where it
   defeated a later task's per-bucket distribution count.  [print_refine_
   report] in bin/main.ml keeps its own separate tally and must key the same
   way, or the two can disagree. *)
let summary () =
  let proved = ref 0 and violated = ref 0 in
  let skips : (string, int) Hashtbl.t = Hashtbl.create 8 in
  List.iter
    (fun o ->
      match o.verdict with
      | Proved -> incr proved
      | Violated -> incr violated
      | Trusted -> ()
      | Skipped r ->
        let name = reason_name r in
        Hashtbl.replace skips name (1 + Option.value ~default:0 (Hashtbl.find_opt skips name)))
    !log;
  (!proved, !violated, Hashtbl.fold (fun name n acc -> (name, n) :: acc) skips [])

(* The `by kind:` line of `--refine-report` (bin/main.ml), here so it can be
   tested.  The termination count (termination design §6) is printed only
   when there is one: such obligations exist only for an `@[decreases]`
   function or under `--termination-report`, so every other report keeps the
   exact line it always had.  The overflow count follows the same rule: only a
   `cap no_panic` module with Int arithmetic has any. *)
let by_kind_line (os : t list) : string =
  let count k = List.length (List.filter (fun o -> o.kind = k) os) in
  let termination = count Termination in
  let overflow = count Overflow in
  let assertion = count Assertion in
  Printf.sprintf "  by kind: %d precondition, %d postcondition, %d division%s%s%s" (count Precondition)
    (count Postcondition) (count Division)
    (if termination > 0 then Printf.sprintf ", %d termination" termination else "")
    (if overflow > 0 then Printf.sprintf ", %d overflow" overflow else "")
    (if assertion > 0 then Printf.sprintf ", %d assertion" assertion else "")
