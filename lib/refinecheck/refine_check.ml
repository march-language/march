(* Refinement checking (Phases A1b + A2, minimal vertical slice).

   A post-typecheck pass over the AST: it collects functions whose parameters
   carry an `{Int | predicate}` refinement, then walks every call site and, for
   each refined parameter, discharges a verification condition through the A0
   Z3 bridge (`March_refine`).

   A1b: Int/Bool predicates over the binder `_`, literal / refined-local args.
   A2 : the `len` measure and cross-argument predicates, so bounds such as
        `{Int | _ >= 0 && _ < len(xs)}` are checkable when the length is known
        (a list literal) or symbolically related.

   Soundness stance: an argument we cannot reflect (an unconstrained variable,
   a complex expression) is conservatively SKIPPED — no false positives.
   Scope: direct (named) calls only, no path sensitivity. *)

(* Table of contents — the § markers below are greppable:
     grep -n '§' lib/refinecheck/refine_check.ml

     §1  Refined parameters and base-type classification
     §2  SMT sorts: strings, scalars, measures, well-sortedness
     §3  Predicate scope and parameter substitution
     §4  Function signatures, measures, and stdlib-provided names
     §5  ADT and record sorts: registry and SMT preamble builders
     §6  AST traversal helpers and measure gating
     §7  Reflection: March expressions into SMT terms
     §8  Rendering: predicates, models, counterexamples
     §9  Scope — the refined bindings in scope
     §10 The other fact channels: path, launder, recenv, cbenv
     §11 Signature extraction and definition collection
     §12 Name resolution: module paths, aliases, call targets
     §13 Reflecting actual arguments: fields, records, scalars
     §14 Verdict state and withdrawal diagnostics
     §15 check_call — precondition checking at a call site
     §16 Postcondition checking
     §17 Postconditions by induction
     §18 Function-level postcondition entry points and gating
     §19 The visit traversal
     §20 Refinement-placement warnings
     §21 The declaration walk
     §22 Registration and stdlib-shape validation
     §23 Entry point: check_module

   §15 is `check_call`, 1,361 lines and the single largest thing here;
   §16-§18 are its postcondition counterpart. *)


(* ── §1–§6 moved to [Refine_encode] ───────────────────────────────────────
   The four module aliases (A, Smt, Refine, Err) moved with the band and
   arrive through the include, so they are no longer declared above.
   The SMT encoding and sort discipline moved VERBATIM into [Refine_encode].
   [include], not aliases: the included chain owns all 16 of the cells
   reached through this include (9 in [Refine_encode], 1 in
   [Refine_resolve], 6 in [Refine_call]; [Refine_scope] and [Refine_post]
   declare none at top level — [Obligation.log] and [Witness]'s three cells
   are pass state too, but they live outside this include chain) and they
   are written from the far end of this file, so the SAME ref cell must be
   in scope here — see [Refine_encode]'s header. *)
(* ── §1–§11 moved out ─────────────────────────────────────────────────────
   §1–§6 (the SMT encoding and sort discipline) live in [Refine_encode];
   §7–§11 (reflection, rendering, and the two fact channels) live in
   [Refine_scope]; §12–§13 (name resolution, argument reflection) live in
   [Refine_resolve].  Each includes the one below it, so this single include
   brings the whole chain back in its original order.  So this single include
   brings both back, in their original order.  The four module aliases
   (A, Smt, Refine, Err) arrive through it too.

   [include], not aliases: those bands own all 16 of the cells reached
   through this include (9 in [Refine_encode], 1 in [Refine_resolve], 6 in
   [Refine_call]; [Refine_scope] and [Refine_post] declare none at top
   level — [Obligation.log] and [Witness]'s three cells are pass state too,
   but they live outside this include chain) and they are written from the
   far end of this file, so the SAME ref cell must be in scope here. *)
include Refine_param

let check_fn_post_verdict ~root errctx ?emit fd =
  Refine_post.check_fn_post_verdict ~root errctx ?emit fd

(* =================================================================
   §19 The visit traversal
   ================================================================= *)

(* ── An annotated `let`'s refinement is an OBLIGATION, not a promise ───────

   `let ys : {List(Int) | len(_) > 0} = []` used to be believed on sight:
   [scope_add_binding]'s annotated arm admits the predicate into [scope]
   unconditionally, so the annotation became a fact about `ys` and every later
   goal that needed it was PROVED off an expression that plainly violates it.
   Under `cap verified` — whose premise is "if it compiles, it is proved" —
   that is an unsound hole reachable by ordinary, non-adversarial code: an
   author writes an annotation to document an invariant and instead silently
   manufactures it.

   The check is not new machinery.  "Does this expression satisfy this
   predicate" is exactly what [check_call] answers for a call's actual, so the
   binding is reflected AS a one-parameter call: the annotation is the
   precondition, the bound expression is the sole argument.  That inherits the
   definite-failure stance (report only on a positive proof of ¬goal;
   unreflectable or solver-unsure stays a [Skipped]) and every resolver
   [check_call] already has, including the measure and constructor-tag paths
   added for contract composition.

   Two details that are easy to get wrong and are load-bearing:

   - [param_names] carries the LET NAME, not the refinement's binder.
     [check_call] resolves the refined value through [actual_of_name], which
     looks a name up in [param_names]; the binder travels separately in
     [rparam.binder].  All three spellings of the value must land on the same
     actual — `_`, a declared binder (`{v : T | p(v)}`), and the bound name
     itself (`len(ys)`) — and only this arrangement gets the third one.  (This
     is the difference from [callback_sig_of_ty], whose `$cb_arg` placeholder
     is safe precisely because a callback's domain has no name a predicate
     could spell.)

   - The binding's own name is SHADOWED out of all three fact channels first.
     The predicate's `ys` denotes the value being bound here, never an outer
     `ys`; leaving a stale entry visible would let an outer value's fact be
     attributed to this binder, which is the false-positive direction this
     subsystem must never take.  Retiring a fact can only cost precision (a
     skip), never soundness.

   Returns [Some true] when the annotation was PROVED, [Some false] when it was
   violated or left undecided, and [None] when the binding carries no refined
   annotation at all (so the caller falls through to [scope_add_binding]'s
   ordinary postcondition-derived handling).

   The caller uses that verdict to decide whether the predicate may enter
   [scope].  Admitting it on anything but a proof would re-open the hole in a
   quieter form: a `let ys : {List(Int) | len(_) > 0} = zs` the checker cannot
   decide would file a Skipped obligation and then STILL hand `len(ys) > 0` to
   every later goal, so `inner(ys)` would report `Proved` on the strength of a
   premise nobody established.  A proof that rests on an unverified assumption
   is exactly what this change exists to remove, so an unproven annotation
   grants nothing.  That costs precision — an invariant the author knows but
   the checker cannot see is no longer usable — and the cost lands entirely in
   the safe direction, as more skips. *)
let check_let_annotation ?ext ~root errctx defs (ctx : rctx) (path : (A.expr * bool) list)
    (lets : launder) (sc : scope) (re : recenv) (b : A.binding) : bool option =
  match b.A.bind_pat, refined_scope_ty b.A.bind_ty with
  | A.PatVar n, Some (binder, pred, sort) ->
    let name = n.A.txt in
    let names = pat_binders b.A.bind_pat in
    let sg =
      { param_names = [ name ]
      ; param_str = [ sort = Some str_sort ]
      ; param_scalar = [ scalar_sort_or_int sort ]
      ; param_tys = [ b.A.bind_ty ]
      ; refined = [ { idx = 0; binder; pred; sort } ]
      ; ret = None
      ; ret_sort = None
      ; ret_ty = None
      }
    in
    let out = ref None in
    (* [?ext]: the walk's postcondition lookup and scalar demand hook
       ([cx_of]), built for the SHADOWED env from the bound names. *)
    let postcond, demand =
      match ext with Some f -> f names | None -> (postcond_of ctx defs, None)
    in
    (* Every fact channel is shadowed by the names this binding introduces —
       see [call_ctx]'s note: all of them, or none. *)
    let cx =
      { root
      ; errctx
      ; postcond
      ; path = path_shadow path names
      ; lets = launder_shadow lets names
      ; sc = scope_shadow sc names
      ; re = recenv_shadow re names
      ; binds = List.filter (fun (n, _) -> not (List.mem n names)) ctx.binds
      ; demand
      }
    in
    check_call cx ~span:n.A.span
      ~callee:(Printf.sprintf "let %s" name)
      ~subject:Bound_expr ~verdict_out:out sg
      [ b.A.bind_expr ]
      { idx = 0; binder; pred; sort };
    Some (!out = Some Obligation.Proved)
  | _ -> None

(* ── Walk expressions, threading the refined-local scope, the record-typed
   variables ([recenv]) and the path context ─────────────────────────────── *)
(* ── Pass-site contravariance ──────────────────────────────────────────────
   `apply(take_n, -3)` with `fn apply(f : Int -> Int, x : Int) do f(x) end`
   never associates `-3` with `take_n`'s `{Int | _ >= 0}`: the call to `f`
   inside `apply` is through an unrefined callback type, so nothing there
   states the requirement.  The obligation lives at the PASS site instead —
   contravariant subtyping: `take_n` may be passed where `Int -> Int` is
   expected only if the expected domain implies `take_n`'s own parameter
   refinement for every value.  An unrefined domain promises `true`, so
   `true ⇒ _ >= 0` is refuted and the pass is a violation, exactly as
   `take_n(-3)` is.  (Decision (a) of
   specs/plans/2026-09-13-refinement-enforcement-holes-plan.md.)

   The check is phrased as a call `g($cb_x)` on a fresh symbolic argument
   carrying the domain's refinement — [check_call] is reused unchanged, with
   [Callback_domain] selecting the wording.

   Scope: a callable of ONE parameter, or (since 2026-12-13) a NAMED callable
   of several (a top-level or local `fn`, a `let`-bound lambda) passed where
   a curried arrow chain of at least that many domains is expected: one
   symbolic argument per position (`$cb_x`, `$cb_x2`, …).  An INLINE lambda
   of several parameters is not: its annotated accumulator is the fold rule's
   ([annotated_acc_of]).  Anything
   else is neither obliged nor assumed, which is what [pass_site_obligation]
   returning [None] means to BOTH its consumers — the check below, and
   [name_escapes] through [visit_local_fn]'s [pass_checked] — so a pass site
   this function does not oblige is always counted as an escape. *)

(* The signature a call to [fname] is checked against, by either route
   [visit]'s [EApp] arm takes: a resolvable named callee first, else the
   callee env (a refined callback parameter, a local alias, a local `fn` or
   `let`-bound lambda). *)
let callee_sig (ctx : rctx) defs (cb : cbenv) (fname : string) : fn_sig option =
  match resolve_call ctx defs fname with
  | Some (Some sg) -> Some sg
  | _ -> List.assoc_opt fname cb

(* A refined callable in ARGUMENT position, with the name diagnostics call it
   by: a variable whose signature is known (named, aliased, local), or an
   inline lambda whose signature is built on the spot. *)
let callable_sig_of_actual (ctx : rctx) defs (cb : cbenv) (a : A.expr) : (string * fn_sig) option =
  match a with
  | A.EVar { A.txt = g; _ } ->
    (match callee_sig ctx defs cb g with
     | Some sg when sg.refined <> [] -> Some (g, sg)
     | _ -> None)
  | A.ELam (ps, body, sp) ->
    let sg = sig_of_fn (local_fn_def { A.txt = "<lambda>"; A.span = sp } ps None body sp) in
    if sg.refined <> [] then Some ("<lambda>", sg) else None
  | _ -> None

let fresh_cb_arg = "$cb_x"

(* The symbolic argument at position [k] of a multi-parameter callable. *)
let fresh_cb_arg_n (k : int) : string = if k = 0 then fresh_cb_arg else fresh_cb_arg ^ string_of_int (k + 1)

(* The abstract refinements a call's callee declares (design 2026-09-20 §1),
   memoised per definition key for the module.  [] for anything that is not
   a resolvable top-level definition: a callback parameter, a local, an
   unknown name. *)
let abstracts_tbl : (string, string list) Hashtbl.t = Hashtbl.create 64

let callee_abstracts (ctx : rctx) (fname : string) : string list =
  match resolve_key ctx fname with
  | None -> []
  | Some key ->
    (match Hashtbl.find_opt abstracts_tbl key with
     | Some ns -> ns
     | None ->
       let ns =
         match Hashtbl.find_opt fn_defs_tbl key with
         | Some (_, fd) -> Refine_abstract.names ~is_known:known_predicate_fn fd
         | None -> []
       in
       Hashtbl.replace abstracts_tbl key ns;
       ns)

(* The module's enforced actor-handler contracts, message name -> signature
   ([Refine_scope.collect_handler_sigs]).  Per module like [strict_verified]:
   set by [check_module] before the walk, consulted by [visit]'s [ECon] arm
   (the obligation) and [visit_decl]'s `DActor` arm (the assumption).  A name
   absent here is either unrefined or withdrawn for a clash; both sides treat
   absence the same way, so obligation and assumption can never disagree. *)
let handler_sigs : (string, fn_sig) Hashtbl.t ref = ref (Hashtbl.create 1)

(* The module's enforced stored-field contracts ([Refine_scope.collect_ctor_sigs]),
   per module like [handler_sigs] and read by the same two kinds of site:
   constructions (the obligation) and [recenv] entries (the assumption). *)
let ctor_sigs : ctor_sigs ref = ref { by_ctor = Hashtbl.create 1; by_fields = Hashtbl.create 1 }

let bare_ctor (c : string) : string =
  match String.rindex_opt c '.' with
  | Some i -> String.sub c (i + 1) (String.length c - i - 1)
  | None -> c

(* Check the fields of a construction of [callee] against its constructor
   signature: [fields] by name, [only] restricting the obligations to the
   named fields (an update touches only those; the untouched ones keep the
   value the variable already held, whose contract was established where it
   was built).  A literal missing a declared field is skipped, not guessed. *)
let check_ctor_fields (cx : call_ctx) ~(span : A.span) ~(callee : string) (sg : fn_sig)
    (fields : (string * A.expr) list) ~(only : string list option) : unit =
  let args = List.map (fun pn -> List.assoc_opt pn fields) sg.param_names in
  if List.for_all Option.is_some args then begin
    let args = List.filter_map Fun.id args in
    List.iter
      (fun rp ->
        let pn = List.nth sg.param_names rp.idx in
        if (match only with None -> true | Some us -> List.mem pn us) then
          check_call cx ~span ~callee sg args rp)
      sg.refined
  end
(* The facts a [recenv] entry contributes — see [Refine_scope.field_facts]. *)
let facts_of_recenv_entry ~(span : A.span) ((x, sort) : string * string) : (A.expr * bool) list =
  match ctor_of_sort sort with
  | Some c ->
    (match Hashtbl.find_opt !ctor_sigs.by_ctor c with
     | Some sg -> field_facts x ~span sg
     | None -> [])
  | None -> []

(* A record parameter's own refinement, `r : {T | _.v > 0}`, as a path fact
   over `r`.  The scope fact alone reached a postcondition but not a call's
   precondition (`need(r.v)` was solver-undecided while the same field
   refinement stored on `T` proved), and it is what [Refine_anon] lifts an
   anonymous record parameter's field refinements into. *)
let record_param_refinement_facts (p : A.param) : (A.expr * bool) list =
  match Option.map unlinear p.A.param_ty with
  | Some (A.TyRefine (_, b, pred)) ->
    let x = p.A.param_name in
    let v = A.EVar { A.txt = x.A.txt; A.span = x.A.span } in
    (* `_`, a declared binder, or the parameter's own name: every spelling
       of the subject, as [Refine_scope.field_facts] reads them. *)
    let env = ("_", v) :: (match b with Some b -> [ (b.A.txt, v) ] | None -> []) in
    [ (subst_params env pred, false) ]
  | _ -> []

let params_field_facts ~(span : A.span) (ps : A.param list) : (A.expr * bool) list =
  List.concat_map
    (fun (p : A.param) ->
      match record_sort_of_ty p.A.param_ty with
      | Some s -> facts_of_recenv_entry ~span (p.A.param_name.A.txt, s) @ record_param_refinement_facts p
      | None -> [])
    ps

(* A refined parameter's conjunct that calls a function, `okz(_)` or
   `!okz(_)`, read over the parameter (`_` and the declared binder become its
   name): a path fact for the body.  The scope channels load only the measures
   and constructor tests of a datatype value's promise, so such a conjunct was
   dropped and a lemma could not use its own hypothesis (todo
   2026-11-04-lemma-hypothesis-reflected-call-not-assumed).  A path fact that is
   a Bool call is reflected, and unfolded by stage 2, like any `if okz(g)`.
   Every call site is obliged to establish it, as for any refined parameter.
   The call keeps its span, which is what resolves it to its logic symbol. *)
(* `is_Some`, `is_Cons`: a constructor tester, which the tester loader owns.  It
   deliberately fires only for the goal's own constructor (test `compose-tag`). *)
let is_ctor_tester (f : string) : bool =
  String.length f > 3 && String.sub f 0 3 = "is_"
  && match f.[3] with 'A' .. 'Z' -> true | _ -> false

let fnparams_call_facts (ps : A.fn_param list) : (A.expr * bool) list =
  List.concat_map
    (function
      | A.FPNamed p | A.FPDefault (p, _) -> (
        match Option.map unlinear p.A.param_ty with
        | Some (A.TyRefine (_, binder, pred)) ->
          let x = p.A.param_name.A.txt and self = binder_name binder in
          let rec sub (e : A.expr) : A.expr =
            match e with
            | A.EVar n when n.A.txt = "_" || n.A.txt = self -> A.EVar { n with A.txt = x }
            | A.EApp (f, args, sp) -> A.EApp (f, List.map sub args, sp)
            | A.ECon (c, args, sp) -> A.ECon (c, List.map sub args, sp)
            | A.ETuple (es, sp) -> A.ETuple (List.map sub es, sp)
            | A.EField (e, n, sp) -> A.EField (sub e, n, sp)
            | e -> e
          in
          List.filter_map
            (fun conj ->
              let call = match conj with A.EApp (A.EVar { A.txt = "not"; _ }, [ c ], _) -> c | c -> c in
              match call with
              | A.EApp (A.EVar { A.txt = f; _ }, _ :: _, _)
                when (not (List.mem f predicate_operators)) && (not (is_measure_app f))
                     && not (is_ctor_tester f) ->
                Some (sub conj, false)
              | _ -> None)
            (pred_conjuncts pred)
        | _ -> [])
      | A.FPPat _ -> [])
    ps

let fnparams_field_facts ~(span : A.span) (ps : A.fn_param list) : (A.expr * bool) list =
  params_field_facts ~span
    (List.filter_map (function A.FPNamed p | A.FPDefault (p, _) -> Some p | A.FPPat _ -> None) ps)

(* ── `impl` method dispatch by receiver type (plan phase 5) ────────────────
   [impl_sigs]: every refined `impl` method's signature, by bare method name
   then impl type ([Refine_scope.collect_impl_sigs]).  [call_type_map]: the
   typechecker's span -> type table, handed in by the driver
   ([check_module ?type_map]); absent under the test harness and any caller
   that does not typecheck first, in which case an ambiguous method call is a
   recorded skip rather than a guess. *)
let impl_sigs : (string, (string * fn_sig) list) Hashtbl.t ref = ref (Hashtbl.create 1)
(* [call_type_map] itself is defined in [Refine_encode], so the call-site
   builder ([Refine_call]) can read caller sorts from it too. *)

(* The bare constructor name of an expression's checked type, when the
   typechecker recorded one and it is a plain constructor: the same rule
   compilation dispatches an interface method by
   ([Lower_state.resolve_iface_method]). *)
let receiver_type_of (a : A.expr) : string option =
  match !call_type_map with
  | None -> None
  | Some tm ->
    (match Hashtbl.find_opt tm (March_typecheck.Typecheck.span_of_expr a) with
     | None -> None
     | Some t ->
       (match March_typecheck.Typecheck.repr t with
        | March_typecheck.Typecheck.TCon (n, _) ->
          Some (match String.rindex_opt n '.' with
                | Some i -> String.sub n (i + 1) (String.length n - i - 1)
                | None -> n)
        | _ -> None))

(* The refined payload type of a session channel's current step, as a
   surface type: [`Send] for a channel at a send (`Client -> Server :
   {Int | _ > 0}`, seen by the client), [`Recv] at a receive.  Read from the
   type the typechecker recorded for [ch]; its projection keeps the payload's
   refinement ([TRefine]).  [None] when no type was recorded, the channel is
   at another step, or the payload is unrefined or has a base this cannot
   spell back as a surface type. *)
let chan_payload_ty (dir : [ `Send | `Recv ]) (ch : A.expr) (sp : A.span) : A.ty option =
  let module T = March_typecheck.Typecheck in
  let nm txt = { A.txt; span = sp } in
  let rec aty (t : T.ty) : A.ty option =
    match t with
    | T.TVar { contents = T.Link t } -> aty t
    | T.TCon (n, args) ->
      let args' = List.filter_map aty args in
      if List.length args' = List.length args then Some (A.TyCon (nm n, args')) else None
    | T.TRefine (base, b, pred) ->
      Option.map (fun base -> A.TyRefine (base, (if b = "_" then None else Some (nm b)), pred)) (aty base)
    | _ -> None
  in
  match !call_type_map with
  | None -> None
  | Some tm ->
    (match Hashtbl.find_opt tm (T.span_of_expr ch) with
     | None -> None
     | Some t ->
       let chan = match T.repr t with T.TLin (_, t) -> T.repr t | t -> t in
       (match chan with
        | T.TChan r ->
          (match dir, T.unfold_srec !r with
           | `Send, (T.SSend ((T.TRefine _ as payload), _) | T.SMSend (_, (T.TRefine _ as payload), _))
           | `Recv, (T.SRecv ((T.TRefine _ as payload), _) | T.SMRecv (_, (T.TRefine _ as payload), _)) ->
             aty payload
           | _ -> None)
        | _ -> None))

(* The signature a `Chan.send(ch, v)` (or `MPST.send(ep, Role, v)`) is
   checked against when the channel's current step declares a refined
   payload: a call whose LAST parameter is that payload type, so [check_call]
   obliges [v] exactly as it obliges a function argument (the session twin of
   an actor message's refined parameter, obliged where the message is
   built).  [arity] is the call's argument count. *)
let chan_send_sig ~(callee : string) ~(arity : int) (ch : A.expr) (sp : A.span) : fn_sig option =
  match chan_payload_ty `Send ch sp with
  | None -> None
  | Some pty ->
    let nm txt = { A.txt; span = sp } in
    let p name ty = { A.param_name = nm name; param_ty = ty; param_lin = A.Unrestricted } in
    let lead = List.init (arity - 1) (fun k -> p (Printf.sprintf "$arg%d" k) None) in
    let fd = Refine_scope.local_fn_def (nm callee)
        (lead @ [ p "$payload" (Some pty) ]) None (A.ETuple ([], sp)) sp in
    let sg = Refine_scope.sig_of_fn fd in
    if sg.refined = [] then None else Some sg

(* An unresolved call whose bare name is an `impl` method: pick the impl for
   the first argument's type and check its contract; when that cannot be
   decided (no type recorded, a type variable, no or several impls for it)
   record one SKIP per distinct candidate predicate so the report counts it
   and `cap verified` escalates it, exactly as [check_call] does for a skip
   of its own. *)
let check_impl_dispatch ~root errctx defs (ctx : rctx) path lets sc re ~(span : A.span)
    (fname : string) (args : A.expr list) : unit =
  let bare = match String.rindex_opt fname '.' with
    | Some i -> String.sub fname (i + 1) (String.length fname - i - 1) | None -> fname in
  (* The same competitor rule [adoptable_impl_methods] applies, failing
     closed the same way: a `use` that binds this bare name (an enumerated
     import naming it), or one whose import set cannot be enumerated at all
     ([UseAll] / [UseExcept] — a bare `import Other` parses to [UseAll]),
     means the call may denote the imported function, not any impl, and
     checking it against an impl's contract would be the false positive this
     subsystem must never have.  Widened to EVERY `use` in scope rather than
     the decl list's own, since [ctx.uses] carries all of them. *)
  let use_competes =
    String.contains fname '.' = false
    && List.exists
         (fun (_, sel, _) ->
           match sel with
           | A.UseAll | A.UseExcept _ -> true
           | A.UseNames ns -> List.exists (fun (n : A.name) -> n.A.txt = bare) ns
           | A.UseSingle -> false)
         ctx.uses
  in
  match Hashtbl.find_opt !impl_sigs bare with
  | None -> ()
  | Some _ when use_competes -> ()
  | Some impls ->
    let chosen =
      match args with
      | a :: _ ->
        (match receiver_type_of a with
         | Some tn -> (match List.filter (fun (t, _) -> t = tn) impls with [ (_, sg) ] -> Some sg | _ -> None)
         | None -> None)
      | [] -> None
    in
    (match chosen with
     | Some sg ->
       let cx = { root; errctx; postcond = postcond_of ctx defs; path; lets; sc; re; binds = ctx.binds; demand = None } in
       List.iter (fun rp -> check_call cx ~span ~callee:fname sg args rp) sg.refined
     | None ->
       let reason =
         Obligation.Unreflectable_subject
           (Printf.sprintf
              "the receiver's type does not select one `impl` of `%s` (it is unknown to the \
               typechecker here, a type variable, or several impls match)" bare)
       in
       let preds = List.sort_uniq compare (List.concat_map (fun (_, sg) -> List.map (fun rp -> pred_str rp.pred) sg.refined) impls) in
       List.iter
         (fun predicate ->
           Obligation.record
             { Obligation.span; callee = fname; predicate; verdict = Obligation.Skipped reason
             ; kind = Obligation.Precondition; inst = None };
           if !strict_verified then
             Err.error ~code:Err.Code.refinement_unverified errctx ~span
               (Printf.sprintf
                  "`cap verified` module: cannot verify precondition `%s` on `%s` (%s: %s)\n\
                   note: annotate the receiver so its type selects one `impl`, or remove \
                   `cap verified` from this module — it asks for every obligation to be \
                   discharged"
                  predicate fname (Obligation.reason_name reason) (Obligation.reason_detail reason)))
         preds)

(* Which handler contract the message construction [e] (spelled [c]) must
   meet.  In order:
   - a written actor qualifier, `Tally.Bump` or `Tally_Msg.Bump` (any module
     prefix before it is ignored), selects that actor's handler;
   - otherwise the construction's recorded type, when it is an actor message
     type `Tally_Msg`, does;
   - otherwise the bare name, when one handler owns it program-wide.
   [`Unresolved] is a bare name that two actors (or an actor and a variant)
   share and that refines a handler, built where no type was recorded: its
   contract is recorded as skipped rather than guessed or dropped.  See
   [Refine_scope.collect_handler_sigs]. *)
let handler_resolution (e : A.expr) (c : string)
  : [ `Sig of fn_sig | `Unresolved of fn_sig list | `None ] =
  let segs = String.split_on_char '.' c in
  let bare = List.nth segs (List.length segs - 1) in
  let msg_suffix = Refine_scope.actor_msg_suffix in
  let strip_suffix q =
    let n = String.length q and k = String.length msg_suffix in
    if n > k && String.sub q (n - k) k = msg_suffix then String.sub q 0 (n - k) else q in
  let find actor = Hashtbl.find_opt !handler_sigs (Refine_scope.handler_key actor bare) in
  let written =
    match List.rev segs with
    | _ :: q :: _ -> Option.map (fun sg -> `Sig sg) (find (strip_suffix q))
    | _ -> None in
  match written with
  | Some r -> r
  | None ->
    let typed =
      match receiver_type_of e with
      | Some tn when tn <> strip_suffix tn ->
        Some (match find (strip_suffix tn) with Some sg -> `Sig sg | None -> `None)
      | Some _ -> Some `None   (* a variant's own constructor *)
      | None -> None in
    match typed with
    | Some r -> r
    | None ->
      match Hashtbl.find_opt !handler_sigs bare with
      | Some sg -> `Sig sg
      | None ->
        let tail = msg_suffix ^ "." ^ bare in
        let tl = String.length tail in
        let cands =
          Hashtbl.fold
            (fun k sg acc ->
              let n = String.length k in
              if n > tl && String.sub k (n - tl) tl = tail then sg :: acc else acc)
            !handler_sigs [] in
        if cands = [] then `None else `Unresolved cands

(* The scope entries for the symbolic arguments (one per parameter of the
   callable, 2026-12-13; before, a callable of two or more parameters was
   obliged nowhere), when passing a callable with
   signature [gsg] as argument [i] of a callee with signature [callee_sg] is a
   pass site this check covers; [None] otherwise.  A refined expected domain
   is used as written; an unrefined one becomes `{base | true}` over the
   CALLABLE's own parameter base (the domain may be spelled as a type
   variable, as `List.map`'s is, and still promises nothing). *)
let pass_site_obligation ?(inline_lambda = false) ?(dom_fact = fun (_ : int) -> None)
    (callee_sg : fn_sig) (i : int) (gsg : fn_sig) ~(span : A.span)
  : (string * (string * A.expr * string option) option) list option =
  let n = List.length gsg.param_names in
  let true_over base = A.TyRefine (base, None, A.ELit (A.LitBool true, span)) in
  (* The first [n] domains of the expected arrow chain (`a -> b -> c` is a
     two-parameter callable's type); [None] when the chain is shorter. *)
  let rec doms k (t : A.ty) acc =
    if k = 0 then Some (List.rev acc)
    else match t with A.TyArrow (d, c) -> doms (k - 1) c (d :: acc) | _ -> None
  in
  (* An INLINE lambda of two or more parameters is not obliged here: its
     annotated accumulator is an invariant, checked by the fold rule
     ([annotated_acc_of]), and its element parameter's annotation is inert. *)
  if n < 1 || (inline_lambda && n > 1) then None
  else
    match List.nth_opt callee_sg.param_tys i with
    | Some (Some (A.TyArrow _ as t)) ->
      (match doms n t [] with
       | None -> None
       | Some ds ->
         let own k = Option.join (List.nth_opt gsg.param_tys k) in
         let entries =
           List.mapi
             (fun k dom ->
               let dom_ref =
                 match dom with
                 | A.TyRefine _ -> dom
                 | _ ->
                   (match own k with
                    | Some (A.TyRefine (base, _, _)) -> true_over base
                    | Some base -> true_over base
                    | None -> dom)
               in
               (* [dom_fact k]: what every value the callee can hand an
                  unrefined (type-variable) position is known to satisfy
                  ([pass_site_dom_fact]); it replaces `{base | true}`. *)
               let entry =
                 match dom with
                 | A.TyRefine _ -> refined_scope_ty (Some dom_ref)
                 | _ ->
                   (match dom_fact k with
                    | Some f -> Some f
                    | None -> refined_scope_ty (Some dom_ref))
               in
               (fresh_cb_arg_n k, entry))
             ds
         in
         (* Every position the callable itself refines needs its symbolic
            argument's entry; another position without one (an untyped
            parameter at a type-variable domain) is a name nothing is known
            about.  With one parameter, the entry is required as before. *)
         let needed k =
           n = 1 || (match own k with Some t -> ty_has_refinement t | None -> false)
         in
         if List.for_all Fun.id (List.mapi (fun k (_, e) -> e <> None || not (needed k)) entries)
         then Some entries
         else None)
    | _ -> None

(* A recorded skip filed outside [check_call], for an obligation whose
   subject the checker cannot even attempt: counted by `--refine-report`
   and escalated under `cap verified`, exactly as a [check_call] skip is. *)
let record_skip_obligation errctx ~(span : A.span) ~(callee : string) ~(predicate : string)
    ~(noun : string) ~(what : string) ~(remedy : string) : unit =
  let reason = Obligation.Unreflectable_subject what in
  Obligation.record
    { Obligation.span; callee; predicate; verdict = Obligation.Skipped reason
    ; kind = Obligation.Precondition; inst = None };
  if !strict_verified then
    Err.error ~code:Err.Code.refinement_unverified errctx ~span
      (Printf.sprintf "`cap verified` module: cannot verify %s `%s` on `%s` (%s: %s)\nnote: %s"
         noun predicate callee (Obligation.reason_name reason) (Obligation.reason_detail reason)
         remedy)

(* ── Total twins (diagnostics-depth plan X8, tier 3) ─────────────────────
   When a call fails its callee's precondition, the same function without
   the precondition is often right there: `List.head` / `List.head_opt`,
   `List.nth` / `List.nth_opt`.  A twin is [f ^ "_opt"] where [f] resolves,
   taking as many parameters as [f], refining none of them, and returning
   `Option(R)` or `Result(R, _)` for [f]'s own return type [R].  It is a
   lookup in the definition table (no solver call), made only after the
   call has been reported. *)
let total_twin (ctx : rctx) (fname : string) : (string * string) option =
  let def_of n =
    match resolve_key ctx n with
    | Some key -> Option.map snd (Hashtbl.find_opt fn_defs_tbl key)
    | None -> None in
  let rec strip (t : A.ty) : A.ty =
    match t with
    | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> strip b
    | A.TyCon (n, ts) -> A.TyCon ({ n with A.span = A.dummy_span }, List.map strip ts)
    | A.TyVar n -> A.TyVar { n with A.span = A.dummy_span }
    | A.TyArrow (a, b) -> A.TyArrow (strip a, strip b)
    | A.TyTuple ts -> A.TyTuple (List.map strip ts)
    | t -> t in
  let arity (fd : A.fn_def) =
    match fd.A.fn_clauses with c :: _ -> Some (List.length c.A.fc_params) | [] -> None in
  let refines_a_param (fd : A.fn_def) =
    List.exists (fun (c : A.fn_clause) ->
        List.exists (function
            | A.FPNamed { A.param_ty = Some t; _ } | A.FPDefault ({ A.param_ty = Some t; _ }, _) ->
              let rec refined = function
                | A.TyRefine _ -> true
                | A.TyCon (_, ts) | A.TyTuple ts -> List.exists refined ts
                | A.TyLinear (_, t) -> refined t
                | _ -> false in
              refined t
            | _ -> false) c.A.fc_params) fd.A.fn_clauses in
  let twin = fname ^ "_opt" in
  match def_of fname, def_of twin with
  | Some fd, Some td when arity fd <> None && arity fd = arity td && not (refines_a_param td) ->
    (match fd.A.fn_ret_ty, td.A.fn_ret_ty with
     | Some r, Some (A.TyCon ({ A.txt = ("Option" | "Result") as w; _ }, inner :: _))
       when strip inner = strip r ->
       Some (twin, w)
     | _ -> None)
  | _ -> None

let add_total_twin_note (ctx : rctx) (errctx : Err.ctx) (mark : Err.diagnostic list)
    ~(span : A.span) ~(fname : string) (args : A.expr list) : unit =
  let rec fresh = function
    | l when l == mark -> []
    | [] -> []
    | d :: r -> d :: fresh r in
  let is_precond (d : Err.diagnostic) =
    d.Err.span = span
    && (let sl = Err.slug_of_code d.Err.code in
        sl = Err.Code.refinement_violated || sl = Err.Code.undeclared_requirement) in
  match List.filter is_precond (fresh errctx.Err.diagnostics) with
  | [] -> ()
  | reported ->
    match total_twin ctx fname with
    | None -> ()
    | Some (twin, wrapper) ->
      (* The arguments as the user wrote them; the printer's spelling
         (`Nil` for `[]`) only when the source cannot be read. *)
      let arg_text a =
        match March_typecheck.Typecheck_suggest.text_of (T.span_of_expr a) with
        | Some t when not (String.contains t '\n') -> t
        | _ -> pred_str a in
      let call = Printf.sprintf "%s(%s)" twin (String.concat ", " (List.map arg_text args)) in
      let some, none = if wrapper = "Option" then "Some(v)", "None" else "Ok(v)", "Err(e)" in
      let note = Printf.sprintf
          "`%s` is `%s` without the requirement: it returns `%s` instead of panicking.\n\
           \    match %s do\n\
           \      %s -> …\n\
           \      %s -> …\n\
           \    end"
          twin fname wrapper call some none in
      errctx.Err.diagnostics <- List.map (fun (d : Err.diagnostic) ->
          if List.memq d reported && not (List.mem note d.Err.notes)
          then { d with Err.notes = d.Err.notes @ [ note ] } else d) errctx.Err.diagnostics

(* Plan 2026-11-02 §F4, one step past it: a `refinement_violated` call whose
   arguments are all concrete (closed, or built from the confirmed
   counterexample [Witness.record_example] kept for this call) is RUN, and a
   failure it shows ("running `safe_div(10, 0)` panics: division by zero")
   becomes a note.  Only a named, module-level callee is run: a local (an
   alias `g`, a lambda) may not be what the module environment calls by that
   name.  [Witness.run_call] declines anything it cannot run soundly (an
   effect, the fuel running out, a value it cannot build) and anything that
   does not fail; a declined run adds nothing.  Display only. *)
let add_run_note (ctx : rctx) (errctx : Err.ctx) (mark : Err.diagnostic list)
    ~(span : A.span) ~(fname : string) (args : A.expr list) : unit =
  let rec fresh = function
    | l when l == mark -> []
    | [] -> []
    | d :: r -> d :: fresh r in
  let is_violation (d : Err.diagnostic) =
    d.Err.span = span && Err.slug_of_code d.Err.code = Err.Code.refinement_violated in
  match List.filter is_violation (fresh errctx.Err.diagnostics) with
  | [] -> ()
  | reported ->
    if List.mem fname ctx.locals then ()
    else
      let fd =
        match resolve_key ctx fname with
        | Some key -> Option.map snd (Hashtbl.find_opt fn_defs_tbl key)
        | None -> None in
      match Option.bind fd Witness.qualified_fn_name with
      | None -> ()
      | Some qname ->
        let bindings = Option.value ~default:[] (Hashtbl.find_opt Witness.examples span) in
        match Witness.run_call ~fn_name:qname ~shown_as:fname ~bindings args with
        | None -> ()
        | Some note ->
          errctx.Err.diagnostics <- List.map (fun (d : Err.diagnostic) ->
              if List.memq d reported && not (List.mem note d.Err.notes)
              then { d with Err.notes = note :: d.Err.notes } else d) errctx.Err.diagnostics

let check_pass_sites ?(dom_fact = fun (_ : int) (_ : fn_sig) (_ : int) -> None)
    ~root errctx defs (ctx : rctx) path lets sc re cb ~(span : A.span)
    ~(callee_name : string)
    (callee_sg : fn_sig) (args : A.expr list) : unit =
  List.iteri
    (fun i a ->
      let asp = match a with A.EVar n -> n.A.span | A.ELam (_, _, sp) -> sp | _ -> span in
      (* DOMAIN: contravariance (plan phase 2). *)
      (match callable_sig_of_actual ctx defs cb a with
       | None -> ()
       | Some (gname, gsg) ->
         (match
            pass_site_obligation ~inline_lambda:(match a with A.ELam _ -> true | _ -> false)
              ~dom_fact:(dom_fact i gsg) callee_sg i gsg ~span:asp
          with
          | None -> ()
          | Some entries ->
            let names = List.map fst entries in
            let sc =
              List.filter_map (fun (n, e) -> Option.map (fun e -> (n, e)) e) entries @ scope_shadow sc names
            in
            let cx = { root; errctx; postcond = postcond_of ~cb ctx defs; path; lets; sc; re; binds = ctx.binds; demand = None } in
            let xs = List.map (fun n -> A.EVar { A.txt = n; A.span = asp }) names in
            List.iter
              (fun rp -> check_call cx ~span:asp ~callee:gname ~subject:Callback_domain gsg xs rp)
              gsg.refined));
      (* CODOMAIN: covariance (P3 design §1c).  The callable's own return
         must satisfy the expected codomain refinement for every value it can
         return: a callable with a PROVED return refinement by implication on
         a fresh `$r`, an inline lambda by verifying its body against the
         expected codomain directly, anything else a recorded skip. *)
      match List.nth_opt callee_sg.param_tys i with
      | Some (Some (A.TyArrow (dom, (A.TyRefine _ as cod)))) ->
        (match callback_sig_of_ty (A.TyArrow (dom, cod)) with
         | Some { ret = Some (b, p); ret_sort = srt; _ } ->
           let abs = callee_abstracts ctx callee_name in
           if abs <> []
              && List.exists (fun (n, _, _) -> List.mem n abs) (Refine_abstract.applications p)
           then
             (* A DEFINER: the callable passed here fixes what the abstract
                refinement means at this call (design 2026-09-20 §2b), so it
                satisfies the codomain by construction.  Nothing to oblige;
                the facts it yields are drawn at the call itself. *)
             ()
           else begin
             let cod_sig = elem_sig ~name:"$r" (b, p, srt) in
             let rp = List.hd cod_sig.refined in
             (match a with
              | A.ELam (ps, body, lsp) ->
                (* An unannotated single parameter ranges over the expected
                   DOMAIN — the values the higher-order function may pass it,
                   the pass-site contravariance stance — so it is declared at
                   that type: the model decodes against it, and the witness
                   runs the lambda on it.  A closed lambda is made runnable for
                   the witness ([Witness.with_lambda]); one that names a local
                   of the enclosing function is not, and keeps the old skip. *)
                let ps =
                  match ps with
                  | [ p ] when p.A.param_ty = None -> [ { p with A.param_ty = Some dom } ]
                  | ps -> ps
                in
                (* The expected codomain names the argument by the DOMAIN's
                   binder; this lambda calls it [y].  Rename so the body is
                   checked against a goal about its own parameter — otherwise
                   the binder is a fresh unconstrained constant and a correct
                   lambda is undecided. *)
                let cod =
                  match ps, cod with
                  | [ p ], A.TyRefine (base, cbind, pred) ->
                    let y = p.A.param_name.A.txt in
                    (match dom_binder dom with
                     | Some x
                       when x <> y && (match cbind with Some n -> n.A.txt <> x | None -> true) ->
                       A.TyRefine (base, cbind, subst_params [ (x, A.EVar p.A.param_name) ] pred)
                     | _ -> cod)
                  | _ -> cod
                in
                let lam_name = "<lambda>" in
                let run () =
                  ignore
                    (check_fn_post_verdict ~root errctx
                       (local_fn_def { A.txt = lam_name; A.span = lsp } ps (Some cod) body lsp))
                in
                (* Binder-aware and head-inclusive: a local called as `h(y)`
                   is a capture, a lambda parameter spelled like a local is
                   not.  ([Witness.free_vars] answers [] for any `ELam`, so it
                   made every lambda look closed.) *)
                let captures = List.exists (fun v -> Refine_scope.expr_mentions_free v a) ctx.locals in
                if captures then run () else Witness.with_lambda lam_name a run
              | A.EVar { A.txt = g; _ } ->
                (match callee_sig ctx defs cb g with
                 | Some ({ ret = Some (rb, rq); ret_sort = rsrt; _ } as gsg) ->
                   (* The callable's return names ITS parameter; the expected
                      codomain names [callback_param_name] (see
                      [callback_sig_of_ty]).  Rename the former so both speak of
                      one argument: the implication is then checked for an
                      arbitrary argument value, as covariance requires.  Without
                      it the two names were independent, and a correct
                      `is_pos(n) : {Bool | _ == (n > 0)}` was REJECTED against
                      `_ == (x > 0)` with the witness `n = 0, x = 1`.  A
                      forwarded callback's sig already names
                      [callback_param_name] (the rename is the identity). *)
                   let rq =
                     match gsg.param_names with
                     | [ gp ] when gp <> callback_param_name ->
                       subst_params [ (gp, A.EVar { A.txt = callback_param_name; A.span = asp }) ] rq
                     | _ -> rq
                   in
                   let sc = ("$r", (rb, rq, rsrt)) :: scope_shadow sc [ "$r" ] in
                   let cx = { root; errctx; postcond = postcond_of ~cb ctx defs; path; lets; sc; re; binds = ctx.binds; demand = None } in
                   check_call cx ~span:asp ~callee:g ~subject:Callback_codomain cod_sig
                     [ A.EVar { A.txt = "$r"; A.span = asp } ] rp
                 | _ ->
                   record_skip_obligation errctx ~span:asp ~callee:g ~predicate:(pred_str p)
                     ~noun:"the expected codomain refinement"
                     ~what:(Printf.sprintf "`%s` declares no proved return refinement to imply it from" g)
                     ~remedy:"declare (and prove) a return refinement on the passed function that \
                              implies the expected codomain, or weaken the expected codomain")
              | _ ->
                record_skip_obligation errctx ~span:asp ~callee:"<callable>" ~predicate:(pred_str p)
                  ~noun:"the expected codomain refinement"
                  ~what:"the passed callable is neither a named function, a local, nor an inline lambda"
                  ~remedy:"bind the callable to a name whose return refinement the checker can see")
           end
         | _ -> ())
      | _ -> ())
    args

(* ── Container subtyping: element obligations ─────────────────────────────
   A value flowing into a position typed `List({Int | p})` / `Option({Int |
   p})` — a call argument, a return, an annotated `let`, a record field —
   must have every element satisfy `p`.  Three sources, three verdicts:

   · a LITERAL (`[a, b]` is a `Cons`/`Nil` chain; `Some(x)`): each element is
     checked by [check_call] as an ordinary argument against [elem_sig];
   · a VARIABLE the container env knows (`xs : List({Int | q})`): element
     subtyping, `q ⇒ p` for every element, phrased as a check on the fresh
     symbolic element `$elem` carrying `q` — [Element_domain], with the
     pass-site check's definite-failure rule;
   · anything else (a call result, an unrefined variable): a RECORDED skip,
     counted by `--refine-report` and escalated under `cap verified`.

   Returns whether every element obligation was PROVED — what lets an
   annotated `let` admit its container into the env. *)
let record_elem_skip errctx ~(span : A.span) ~(callee : string) ~(predicate : string)
    ~(what : string) : unit =
  let reason = Obligation.Unreflectable_subject what in
  Obligation.record
    { Obligation.span; callee; predicate; verdict = Obligation.Skipped reason
    ; kind = Obligation.Precondition; inst = None };
  if !strict_verified then
    Err.error ~code:Err.Code.refinement_unverified errctx ~span
      (Printf.sprintf
         "`cap verified` module: cannot verify element refinement `%s` on `%s` (%s: %s)\n\
          note: build the container from elements the checker can see, or bind it to a \
          variable whose declared element type implies the refinement, or remove `cap \
          verified` from this module — it asks for every obligation to be discharged"
         predicate callee (Obligation.reason_name reason) (Obligation.reason_detail reason))

(* The element slot a call's result inherits for type variable [v] of its
   callee, or [None] (see the soundness note inside). *)
let agreed_elem_slot ~(entry_of : A.expr -> entry option) (ctx : rctx)
    (fname : string) (sg : fn_sig) (args : A.expr list) (v : string) : elem option =
  (* SOUNDNESS: the rule may carry [v]'s refinement only if the callee
     cannot MANUFACTURE a [v] (P3 design §2, condition (i)).  Since
     2026-09-18 that is decided by the SOURCE analysis
     ([Refine_param.sources_of]): every position a [v] can enter the callee
     through must be an element of a container argument — a bare [v]
     parameter (`Map.put(m, key, value : v)`) or a callback returning one
     has no element refinement to carry here, so either answers "no" — and
     the callee must be what its signature claims ([parametric_ok], P1/P2).
     A [v] in a callback's DOMAIN is a value the callee hands out, not one
     it receives, so `sort_by(xs, cmp : a -> a -> Bool)` qualifies (the old
     rule refused any non-container occurrence).

     Then EVERY source counts, not the first: `append(pos, neg)` returns
     elements from both, so it carries a slot only when all sources carry
     the SAME one (compared by source rendering, so two spellings of one
     predicate simply lose the fact).  Until 2026-09-18 the first source's
     slot was taken and `append(pos, neg)` was proved all-positive. *)
  (* A slot taken out of an entry here leaves the entry's relations behind
     (they relate components of one entry, which this slot no longer is); a
     nested container slot is a whole value and keeps its own. *)
  let rec follow (entry : entry) (path : (string * int) list) : elem option =
    match path with
    | [] -> None
    | [ (c, j) ] when c = entry.cont -> Option.join (List.nth_opt entry.slots j)
    | (c, j) :: rest when c = entry.cont ->
      (match Option.join (List.nth_opt entry.slots j) with
       | Some (Container inner) -> follow inner rest
       | _ -> None)
    | _ -> None
  in
  let rec key (e : elem option) : string option =
    match e with
    | None -> None
    | Some (Refined (b, p, srt)) ->
      Some (Printf.sprintf "%s|%s|%s" b (pred_str p) (Option.value ~default:"" srt))
    | Some (Container inner) ->
      (* A nested entry's relations are part of what must agree. *)
      let rels =
        List.map
          (fun (r : rel) ->
            Printf.sprintf ";%s|%s"
              (String.concat "," (List.map (fun (j, b, _) -> Printf.sprintf "%d:%s" j b) r.rel_args))
              (pred_str r.rel_pred))
          inner.rels
      in
      Some
        (inner.cont ^ "("
        ^ String.concat "," (List.map (fun e -> Option.value ~default:"-" (key e)) inner.slots)
        ^ String.concat "" rels ^ ")")
  in
  let slot_of_var (v : string) : elem option =
    if List.length sg.param_tys <> List.length args || not (parametric_ok ctx fname [ v ]) then None
    else
      match sources_of sg v with
      | None | Some [] -> None
      | Some srcs ->
        let slots =
          List.map
            (function
              | Src_elem (i, path) ->
                (match Option.bind (List.nth_opt args i) entry_of with
                 | Some entry -> follow entry path
                 | None -> None)
              | Src_bare _ | Src_cod _ -> None)
            srcs
        in
        (match slots with
         | first :: rest ->
           (match key first with
            | Some k when List.for_all (fun e -> key e = Some k) rest -> first
            | _ -> None)
         | [] -> None)
  in
  slot_of_var v

(* ── §2c: a container's element refinement through a POLYMORPHIC call ────
   `let h = first(xs)` with `fn first(xs : List(a)) : Option(a)` and
   `xs : List({Int | p})`: the callee's DECLARED signature puts the type
   variable `a` at a container parameter position whose actual is a
   container-env variable, and at a container position (or bare) in the
   return type — so the result's element (or the result itself) satisfies
   whatever `xs`'s slot for `a` says.  Purely parametric: nothing is
   inferred from any body, only from the declared types; a parameter's own
   refinement wrapper (`{List(a) | len(_) > 0}`, `List.head`'s) is that
   parameter's precondition, checked where the call is, and stripped here.
   Returns the container entry for a container return, the scalar
   refinement for a bare type-variable return, [None] otherwise. *)
let parametric_return ~(entry_of : A.expr -> entry option) (ctx : rctx)
    defs (cb : cbenv) (fname : string) (args : A.expr list)
  : [ `Container of entry | `Scalar of string * A.expr * string option ] option =
  match callee_sig ctx defs cb fname with
  | None -> None
  | Some sg ->
    let strip_refine t =
      match Option.map unlinear t with
      | Some (A.TyRefine (b, _, _)) -> Some (unlinear b)
      | t -> t
    in
    let slot_of_var (v : string) : elem option = agreed_elem_slot ~entry_of ctx fname sg args v in
    (match strip_refine sg.ret_ty with
     | Some (A.TyCon (rc, rargs)) when rargs <> [] && is_container_type rc.A.txt ->
       let rslots = List.map (function A.TyVar tv -> slot_of_var tv.A.txt | _ -> None) rargs in
       (* No relation rides along (multi-arg design §2.5, phase 1b ruling):
          parametricity carries each slot's fact, but a callee parametric in
          [k] and [v] may pair the [k] of one entry with the [v] of another,
          so a relation of the source is not one of the result.  A nested
          container carried whole as a type variable's value
          ([agreed_elem_slot]) keeps its own relations: that value is never
          taken apart. *)
       if List.exists Option.is_some rslots then Some (`Container (entry_of_slots rc.A.txt rslots))
       else None
     | Some (A.TyVar tv) ->
       (match slot_of_var tv.A.txt with Some (Refined r) -> Some (`Scalar r) | _ -> None)
     | _ -> None)

(* ── The container entry an EXPRESSION carries (2026-09-18 plan, Phase 1) ──
   One question, asked by every element-flow site (the obligation side in
   [check_elements], the parametric rule's actuals, a `match` on a container,
   a `let`): which element refinements does this value's container hold?

   - a variable: its [contenv] entry;
   - `e : T`: whatever [e] carries;
   - a call: the parametric rule over the callee's declared signature, with
     the actuals resolved through this same function (`reverse(reverse(xs))`);
     failing that, the callee's DECLARED container return, when every one of
     its tails was proved to meet it ([elem_ret_proved]) and its element
     predicates mention nothing but their own binder, or (since 2026-10-18,
     element-flow follow-ups phase 4) its parameters, read at the call's
     actuals ([lend_entry]).

   Anything else carries nothing. *)
(* Does an element entry's predicate apply any of [names]?  An entry naming a
   callee's abstract refinement (`{a | p(_)}`) is not a fact at a call site:
   `p` means something different at every call and is instantiated there, by
   [abstract_flow], never read from the declaration.  It matters most when the
   CALLER declares an abstract refinement of the same name: [abstract_tyvar_slot]
   then admits the callee's slot, and the caller would read the callee's `p`
   as its own. *)
let entry_mentions (names : string list) (e : entry) : bool =
  let applies p = List.exists (fun (n, _, _) -> List.mem n names) (Refine_abstract.applications_n p) in
  let rec go (e : entry) =
    List.exists slot e.slots || List.exists (fun (r : rel) -> applies r.rel_pred) e.rels
  and slot = function
    | None -> false
    | Some (Refined (_, p, _)) -> applies p
    | Some (Container inner) -> go inner
  in
  names <> [] && go e

(* ── One namespace for a declared element slot (design 2026-10-18
   element-flow follow-ups, phase 0, §1.1) ───────────────────────────────
   An element slot's predicate is in the namespace of the DECLARATION it came
   from: `xs : List({Int | _ < n})` talks about the callee's `n`.  Before it
   is used at a call, it is moved into the caller's namespace by the rule
   [postcond_of] applies to a scalar relational return: a named binder is
   renamed to `_` first (so an actual mentioning a caller `x` cannot be
   captured by a binder `x`), then [classify_pred] over the formals —
   [Closed]: unchanged (byte-identical to the pre-2026-10-18 path);
   [Relational ps]: every [ps] needs a positional actual (a formal recorded
   as "_" never counts) and the actuals are substituted simultaneously;
   [Unusable]: not movable.

   [`Stable] additionally requires every substituted actual to be a
   variable, a literal, or a [let_equality_rhs] shape (an entry that may be
   STORED and read again later); [`Any] admits any actual (a demand, used
   once, here, where each actual denotes exactly the value the callee
   receives).  [Error why] names the first slot that could not be moved. *)
let instantiate_entry ~(mode : [ `Stable | `Any ]) ~(formals : string list) ~(args : A.expr list)
    (entry : entry) : (entry, string) result =
  let env =
    List.mapi (fun i n -> (n, List.nth_opt args i)) formals
    |> List.filter_map (function "_", _ | _, None -> None | n, Some a -> Some (n, a))
  in
  let stable (a : A.expr) =
    match a with A.EVar _ | A.ELit _ -> true | _ -> let_equality_rhs a
  in
  let exception Stuck of string in
  let rec slot (s : elem option) : elem option =
    match s with
    | None -> None
    | Some (Container inner) -> Some (Container (sub_entry inner))
    | Some (Refined (b, p, srt)) ->
      (match classify_pred b formals p with
       | Closed -> s
       | Unusable ->
         raise
           (Stuck
              (Printf.sprintf "its element refinement `%s` mentions a name that is not a parameter"
                 (pred_str p)))
       | Relational ps ->
         (match List.find_opt (fun n -> not (List.mem_assoc n env)) ps with
          | Some n ->
            raise
              (Stuck
                 (Printf.sprintf "its element refinement `%s` mentions `%s`, which has no argument here"
                    (pred_str p) n))
          | None ->
            let sub = List.filter (fun (n, _) -> List.mem n ps) env in
            (match mode, List.find_opt (fun (_, a) -> not (stable a)) sub with
             | `Stable, Some (n, _) ->
               raise
                 (Stuck
                    (Printf.sprintf "the argument for `%s` is not a variable or a literal" n))
             | _ ->
               let p =
                 if b = "_" then p
                 else subst_params [ (b, A.EVar { A.txt = "_"; A.span = A.dummy_span }) ] p
               in
               Some (Refined ("_", subst_params sub p, srt)))))
  (* A relation mentioning nothing but its own binders moves unchanged; one
     relational over the formals too is substituted like a slot, under the
     same [mode] rules, its own binders first renamed to `$s<j>` (slot [j]) so
     no actual can be captured by them. *)
  and sub_entry (e : entry) : entry =
    let rel (r : rel) =
      let own = List.map (fun (_, b, _) -> b) r.rel_args in
      match own with
      | b :: others ->
        (match classify_pred b (others @ formals) r.rel_pred with
         | Closed -> r
         | Relational ps when List.for_all (fun n -> List.mem n own) ps -> r
         | Relational ps ->
           let ps = List.filter (fun n -> not (List.mem n own)) ps in
           (match List.find_opt (fun n -> not (List.mem_assoc n env)) ps with
            | Some n ->
              raise
                (Stuck
                   (Printf.sprintf "its element relation `%s` mentions `%s`, which has no argument here"
                      (pred_str r.rel_pred) n))
            | None ->
              let sub = List.filter (fun (n, _) -> List.mem n ps) env in
              (match mode, List.find_opt (fun (_, a) -> not (stable a)) sub with
               | `Stable, Some (n, _) ->
                 raise (Stuck (Printf.sprintf "the argument for `%s` is not a variable or a literal" n))
               | _ when not (List.exists (fun (_, a) -> expr_mentions own a) sub) ->
                 (* No actual mentions a binder of the relation: substitute
                    in place, so a diagnostic keeps the declared binders
                    (`y > x + 100`, review minor). *)
                 { r with rel_pred = subst_params sub r.rel_pred }
               | _ ->
                 let fresh j = "$s" ^ string_of_int j in
                 let ren = List.map (fun (j, b, _) -> (b, A.EVar { A.txt = fresh j; A.span = A.dummy_span })) r.rel_args in
                 { rel_args = List.map (fun (j, _, m) -> (j, fresh j, m)) r.rel_args
                 ; rel_pred = subst_params sub (subst_params ren r.rel_pred) }))
         | Unusable ->
           raise (Stuck (Printf.sprintf "its element relation `%s` mentions a name that is not a parameter" (pred_str r.rel_pred))))
      | [] -> r
    in
    { e with slots = List.map slot e.slots; rels = List.map rel e.rels }
  in
  match sub_entry entry with
  | e -> Ok e
  | exception Stuck why -> Error why

(* ── Relational element returns as call-site facts (design 2026-10-18
   element-flow follow-ups, phase 4, §2) ─────────────────────────────────
   A proved container return whose element refinement names a parameter
   (`below(n) : List({Int | _ < n})`) is a fact at a call once the call's
   actuals replace the parameters, exactly as [postcond_of]'s [Relational]
   arm moves a scalar relational return.  [`Stable] only: the entry may be
   STORED ([contenv], under a `let`) and read again later, and a stored
   entry naming only variables and literals is retired by mention
   ([cont_shadow]) the moment one of them is rebound.  Each top-level slot
   moves on its own; one that cannot move (an unstable actual, a missing
   argument) is [None], weaker and sound.  [None] when no slot survives, so
   the caller's other routes still get their turn. *)
let lend_entry ~(formals : string list) ~(args : A.expr list) (e : entry) : entry option =
  (* Slot by slot.  A relation mentioning nothing but its own binders needs
     no moving and is kept; one naming a parameter is not lent (a lost fact,
     sound on this have side). *)
  let slots' =
    List.map
      (fun s ->
        match instantiate_entry ~mode:`Stable ~formals ~args (entry_of_slots e.cont [ s ]) with
        | Ok { slots = [ s' ]; _ } -> s'
        | _ -> None)
      e.slots
  in
  let rels = List.filter (fun r -> entry_is_closed { cont = e.cont; slots = []; rels = [ r ] }) e.rels in
  if List.exists Option.is_some slots' || rels <> [] then Some (normalize_entry { cont = e.cont; slots = slots'; rels })
  else None

(* Can [entry] be moved to a call's namespace at all: every predicate
   [Closed] or [Relational] over [formals] (a name that is no parameter, a
   captured variable or a module-level name, is [Unusable]: never lent). *)
let rec entry_movable ~(formals : string list) (e : entry) : bool =
  List.for_all
    (function
      | None -> true
      | Some (Refined (b, p, _)) -> classify_pred b formals p <> Unusable
      | Some (Container inner) -> entry_movable ~formals inner)
    e.slots
  && List.for_all
       (fun (r : rel) ->
         match List.map (fun (_, b, _) -> b) r.rel_args with
         | b :: others -> classify_pred b (others @ formals) r.rel_pred <> Unusable
         | [] -> false)
       e.rels

(* The formals a top-level definition's declared return is read under: the
   first clause's parameter names ([sig_of_fn]), but only when EVERY clause
   names its parameters alike.  The definition side checks each clause's
   tails against the one declared return under that clause's own names, so
   with two spellings (`f(n, m)` / `f(m, n)`) "proved" would not be about
   one namespace, and nothing relational is lent (conservative). *)
let uniform_formals (fd : A.fn_def) : string list option =
  match fd.A.fn_clauses with
  | [] -> None
  | c :: cs ->
    let names (c : A.fn_clause) = List.map param_name_of c.A.fc_params in
    let f0 = names c in
    if List.for_all (fun c -> names c = f0) cs then Some f0 else None

(* Does the structural induction hypothesis ([elem_ret_hyp]) cover the call
   [fname(args)]?  It must be a call to the function being walked (not a
   local or callback of the name), some argument must be a structural
   subvariable of its parameter, and every DEFINER position of an abstract
   refinement must receive the function's own parameter, unshadowed
   (review of a2f9fb2a5: `filt(t, fn y -> true)` returned elements that
   satisfy `true`, and the hypothesis read them as `p`; so did a swapped
   pair of definers, a name rebound to another lambda, and an alias, which
   is declined too). *)
(* Termination phase 3 (§4.2): [?span], the call's span, also qualifies the
   call when it is an eligible SELF-edge span of a certified SCC
   ([Refine_post.ih_spans]: rule (a) held there), with no structural
   argument.  The definer condition is unchanged either way. *)
let hyp_applies ?span (ctx : rctx) (cb : cbenv) (fname : string) (args : A.expr list)
    (((self, self_span), sets, definers) :
      (string * A.span) * (string, unit) Hashtbl.t list * (int * string * fn_sig) list) : bool =
  fname = self && (not (List.mem fname ctx.locals)) && (not (List.mem_assoc fname cb))
  && List.length sets = List.length args
  && (List.exists2
        (fun a set -> match a with A.EVar { A.txt = v; _ } -> Hashtbl.mem set v | _ -> false)
        args sets
      || match span with Some sp -> ih_self_edge sp ~callee:self_span | None -> false)
  && List.for_all
       (fun (i, n, sg) ->
         (match List.nth_opt args i with Some (A.EVar { A.txt = v; _ }) -> v = n | _ -> false)
         && match List.assoc_opt n cb with Some sg' -> sg' == sg | None -> false)
       definers

(* The structural self-call hypothesis of a LOCAL `fn` with a declared
   container return (O1, 2026-10-24; design 2026-10-18 element-flow
   follow-ups G3-3, "the same structural rule plus scoping"): while
   [visit_local_fn] walks the local's body, a call whose [cbenv] entry IS
   the local's signature (physically, so a shadowing rebinding of the name
   is never a self-call) with some argument a structural subvariable of its
   parameter ([structural_subvars], ambiguous names removed) carries the
   declared entry — closed, or relational over the local's own formals and
   read at the self-call's actuals ([lend_entry]).  Set only for a walk
   whose verdict a scratch walk under the same hypothesis already PROVED
   (the top-level [gating_elem_returns] discipline), so a proof from an
   unproved hypothesis is never recorded. *)
let local_elem_hyp : (fn_sig * (string, unit) Hashtbl.t list * entry * string list * A.span) option ref =
  ref None

let rec container_entry_of_expr (ctx : rctx) defs (cb : cbenv) (ce : contenv) (e : A.expr)
  : entry option =
  match e with
  | A.EVar { A.txt = x; _ } -> List.assoc_opt x ce
  | A.EAnnot (e', _, _) -> container_entry_of_expr ctx defs cb ce e'
  | A.EApp (A.EVar { A.txt = fname; _ }, args, csp) ->
    let other () =
      match
        parametric_return ~entry_of:(container_entry_of_expr ctx defs cb ce) ctx defs cb fname args
      with
      | Some (`Container entry) -> Some entry
      | _ -> declared_elem_return ~args ctx cb fname
    in
    let local_hyp =
      match !local_elem_hyp with
      | Some (lsg, sets, entry, formals, lspan)
        when (match List.assoc_opt fname cb with Some s -> s == lsg | None -> false)
             && List.length sets = List.length args
             && (List.exists2
                   (fun a set -> match a with A.EVar { A.txt = v; _ } -> Hashtbl.mem set v | _ -> false)
                   args sets
                 (* Termination phase 3: an eligible self-edge span of a
                    certified local SCC, as [hyp_applies] widens. *)
                 || ih_self_edge csp ~callee:lspan) ->
        Some (if entry_is_closed entry then Some entry else lend_entry ~formals ~args entry)
      | _ -> None
    in
    (match !elem_ret_hyp with
     | _ when local_hyp <> None ->
       (match Option.get local_hyp with Some e -> Some e | None -> other ())
     | Some (self, sets, Single entry, definers, formals)
       when hyp_applies ~span:csp ctx cb fname args (self, sets, definers) ->
       (* A closed hypothesis is the entry itself (unchanged); a relational
          one is read at THIS self-call's actuals (phase 4, §2.3), and one
          whose actuals do not move falls through to the other routes. *)
       if entry_is_closed entry then Some entry
       else (match lend_entry ~formals ~args entry with Some e -> Some e | None -> other ())
     | _ -> other ())
  | _ -> None

(* The declared container return of [fname], as a fact at its call site.  A
   callback parameter or local shadowing the name resolves to it, never to
   the global ([resolve_key] honours [ctx.locals]); a name the definition
   table does not know carries nothing.

   [?args]: the call's actuals (design 2026-10-18 element-flow follow-ups,
   phase 4, §2.1).  With them a RELATIONAL entry is lent too, read at those
   actuals ([lend_entry]); without them (a callable passed as a value, which
   has no actuals) only a closed entry is, as before. *)
and declared_elem_return ?(args : A.expr list option) (ctx : rctx) (cb : cbenv) (fname : string)
  : entry option =
  let relational ~formals entry =
    match args with
    | Some args when List.length args = List.length formals -> lend_entry ~formals ~args entry
    | _ -> None
  in
  match List.assoc_opt fname cb with
  (* A refined callback PARAMETER's container codomain: every pass site was
     obliged to meet it ([check_pass_site_elements]).  Only a signature
     [callback_sig_of_ty] built carries this marker; a local `fn`, a
     `let`-bound lambda or an alias does not, and carries nothing here. *)
  | Some sg when (match sg.param_names with n :: _ -> n = callback_param_name | [] -> false) ->
    (match elem_refinement sg.ret_ty with
     | Some entry when entry_is_closed entry -> Some entry
     | _ -> None)
  (* A local `fn` whose every tail was proved to meet its declared container
     return ([visit_local_fn], design 2026-10-18 element-flow follow-ups,
     phase 3): exactly that signature, physically, so a same-named global
     or another local never lends through it.  Only an entry closed or
     relational over the local's own parameters was registered (phase 4);
     a relational one is read at the call's actuals. *)
  | Some sg when List.memq sg !local_elem_ret_proved ->
    (match elem_refinement sg.ret_ty with
     | Some entry when entry_is_closed entry -> Some entry
     | Some entry -> relational ~formals:sg.param_names entry
     | _ -> None)
  | Some _ -> None
  | None ->
    match resolve_key ctx fname with
    | Some key when Hashtbl.mem elem_ret_proved key ->
      (match Hashtbl.find_opt fn_defs_tbl key with
       | Some (_, fd) ->
         (match elem_refinement fd.A.fn_ret_ty with
          | Some entry when entry_mentions (callee_abstracts ctx fname) entry -> None
          | Some entry when entry_is_closed entry -> Some entry
          | Some entry ->
            (match uniform_formals fd with Some formals -> relational ~formals entry | None -> None)
          | _ -> None)
       | None -> None)
    (* An ASSUMED element return (multi-arg design §7.2): taken on trust,
       counted `trusted` at the definition.  Only a closed entry free of the
       callee's abstract refinements; a relational one is not lent (the
       contract names no proof of how the parameters flow). *)
    | Some key when Hashtbl.mem elem_ret_assumed key ->
      (match Hashtbl.find_opt fn_defs_tbl key with
       | Some (_, fd) ->
         (match elem_refinement fd.A.fn_ret_ty with
          | Some entry when entry_mentions (callee_abstracts ctx fname) entry -> None
          | Some entry when entry_is_closed entry -> Some entry
          | _ -> None)
       | None -> None)
    | _ -> None

(* The declared TUPLE element return of [fname] (leftovers design 2026-10-18
   §5.2, §5.4), one entry per component, as a fact at a call site: only once
   every tail was proved to meet it ([elem_ret_proved]), and per component
   under [declared_elem_return]'s conditions (closed, free of the callee's
   abstract refinements, which mean something different at every call).  A
   callback parameter or local of the name carries nothing.  [~args]: a
   component relational over the parameters is read at those actuals, as
   [declared_elem_return] reads a single container (phase 4). *)
let declared_tuple_return ~(args : A.expr list) (ctx : rctx) (cb : cbenv) (fname : string)
  : entry option list option =
  if List.mem_assoc fname cb then None
  else
    match resolve_key ctx fname with
    | Some key when Hashtbl.mem elem_ret_proved key ->
      (match Hashtbl.find_opt fn_defs_tbl key with
       | Some (_, fd) ->
         (match ret_elems_of_ty fd.A.fn_ret_ty with
          | Some (Tuple comps) ->
            let abs = callee_abstracts ctx fname in
            let formals =
              match uniform_formals fd with
              | Some fs when List.length fs = List.length args -> Some fs
              | _ -> None
            in
            Some
              (List.map
                 (function
                   | Some e when entry_mentions abs e -> None
                   | Some e when entry_is_closed e -> Some e
                   | Some e ->
                     (match formals with Some formals -> lend_entry ~formals ~args e | None -> None)
                   | None -> None)
                 comps)
          | _ -> None)
       | None -> None)
    | _ -> None

(* A lambda tail is checked in the env at the LAMBDA, not at the tail
   ([demand_flow]'s [lambda_ok], [check_pass_site_elements]), so a name it
   mentions that was bound on the way down ([tails_bound]'s [bound]: an inner
   `let`, a `match` arm's pattern, a local `fn`) would be read as the
   caller's.  `sum_pos(map(ys, fn y -> let k = 0 - 5; k))` with a caller `k
   : {Int | _ > 0}` was proved.  [Some n]: the tail is not checked.  The
   scalar post engine's rule ([Refine_post.check_post_induction]'s
   [check_tails]); found while fixing design 2026-10-18 element-flow
   follow-ups row z2, of which it is the lambda twin. *)
let lambda_tail_rebinds (bound : string list) (t : A.expr) : string option =
  List.find_opt (fun n -> expr_mentions [ n ] t) bound

(* ── Domain facts for an inline lambda (2026-09-18 plan, Phase 3, §4.4) ──
   `List.map(pos, fn y -> …)` with `map(xs : List(a), f : a -> b)`: every `a`
   the callee can hand the lambda came from one of `a`'s sources, and when
   every source is an element whose slot is the same refinement `q` (here
   `pos`'s), the lambda's parameter may assume `q`.  Same preconditions as the
   element rule ([agreed_elem_slot]: P1/P2 and agreeing element sources).
   Since 2026-10-18 (element-flow follow-ups design, phase 1, §4) every
   parameter of a multi-parameter lambda gets the fact of ITS arrow-chain
   position: `zip_with(xs, ys, fn (x, y) -> …)` with `f : a -> b -> c` gives
   `x` `xs`'s slot and `y` `ys`'s; `sort_by`'s `a -> a -> Bool` gives both
   parameters `a`'s.  The argument never used the parameter count: every `aj`
   value the callee hands position `j` came from a source of `aj`.

   [lambda_domain_facts]: the positions [j] of parameter [i]'s arrow chain
   whose domain is a bare type variable with an agreed SCALAR element slot,
   as [(j, q)].  Only [agreed_elem_slot], which needs EVERY source of the
   variable to be an element: a variable a callback can produce or the
   caller hands over bare (`fold_left`'s accumulator `b`, with its bare
   `acc` and the callback's `b` result) never qualifies.  That is the line
   with specs/2026-10-18-fold-accumulator-invariants-design.md: assuming a
   DEMAND on `acc` is an inductive invariant, not a domain fact. *)
let lambda_domain_facts (ctx : rctx) defs (cb : cbenv) (ce : contenv) (fname : string)
    (sg : fn_sig) (args : A.expr list) (i : int) : (int * (string * A.expr * string option)) list =
  match Option.join (List.nth_opt sg.param_tys i) with
  | None -> []
  | Some t ->
    let doms, _ = arrow_chain t in
    List.concat
      (List.mapi
         (fun j dom ->
           match strip_ty dom with
           | A.TyVar a ->
             (match
                agreed_elem_slot ~entry_of:(container_entry_of_expr ctx defs cb ce) ctx fname sg args a.A.txt
              with
              | Some (Refined q) -> [ (j, q) ]
              | _ -> [])
           | _ -> [])
         doms)

(* Returns the lambda's parameters with those facts put back, or [None] when
   no parameter gets one.  Guards (design §4.3):
   - G2-1: a one-parameter lambda takes position 0 of any chain (the
     pre-2026-10-18 rule, unchanged); a lambda of [k >= 2] parameters needs a
     chain of exactly [k] domains.  A nested `fn a -> fn b -> …` is not
     peeled.
   - G2-2: a parameter annotated with a refinement anywhere declines the
     WHOLE lambda: [visit_lambda ~assume:true] assumes every parameter's
     annotation, and nobody checked that one.  A fact replaces only an
     unannotated or plainly typed ([TyCon]) parameter's annotation.
   - G2-3: a fact [q] that mentions ANY of the lambda's parameter names (its
     binder aside, when the binder is the receiving parameter's own name) is
     not given: `xs : List({Int | _ < n})` zipped with `fn (y, n) -> …` would
     read the caller's `n` as the lambda's (phase 0's row z4, per position).
   [?peeled]: the parameters of a curried lambda read as one ([peel_lambda],
   fold-invariants design phase 2): `fn a -> fn x -> …` against `b -> a ->
   b` gives the INNER `x` position 1's fact, by the same argument (every
   value the callee hands position 1 came from a source of its variable).
   The guards above run over every peeled parameter. *)
let lambda_domain_params ?(peeled : A.param list option) (ctx : rctx) defs (cb : cbenv) (ce : contenv)
    (fname : string) (sg : fn_sig) (args : A.expr list) (i : int) : A.param list option =
  let lam =
    match List.nth_opt args i, peeled with
    | Some (A.ELam (_ :: _, _, _)), Some (_ :: _ as ps) -> Some ps
    | Some (A.ELam ((_ :: _ as ps), _, _)), _ -> Some ps
    | _ -> None
  in
  match lam, Option.join (List.nth_opt sg.param_tys i) with
  | Some ps, Some t ->
    let k = List.length ps in
    let chain = List.length (fst (arrow_chain t)) in
    let own_refined (p : A.param) =
      match p.A.param_ty with Some pt -> ty_has_refinement pt | None -> false
    in
    if (if k = 1 then chain < 1 else chain <> k) || List.exists own_refined ps then None
    else
      (* A wildcard parameter binds nothing, so it captures nothing; kept,
         it would match every fact's default `_` binder and decline the
         sibling's fact (`fn (_, y) -> need_pos(y)`). *)
      let names =
        List.filter_map
          (fun (p : A.param) -> match p.A.param_name.A.txt with "_" -> None | n -> Some n)
          ps
      in
      let wild = List.length names < k in
      let facts = lambda_domain_facts ctx defs cb ce fname sg args i in
      let given = ref false in
      let ps' =
        List.mapi
          (fun j (p : A.param) ->
            match List.assoc_opt j facts, p.A.param_ty with
            | Some ((b, qp, srt) as q), (None | Some (A.TyCon _))
              when p.A.param_name.A.txt <> "_"
                   && not
                     (expr_mentions
                        (List.filter (fun n -> not (n = b && n = p.A.param_name.A.txt)) names)
                        qp) ->
              (* With a wildcard sibling, the fact is spelled with the
                 parameter's own name as its binder: binding `_` shadows
                 every scope entry that mentions `_` ([scope_add_param]), so a
                 default-binder `{Int | _ > 0}` on `x` in `fn (x, _)` would
                 be retired the moment `_` is bound. *)
              let q =
                if b = "_" && wild then
                  let x = p.A.param_name.A.txt in
                  (x, subst_params [ ("_", A.EVar { A.txt = x; A.span = A.dummy_span }) ] qp, srt)
                else q
              in
              (match ty_of_refined q with
               | Some ty -> given := true; { p with A.param_ty = Some ty }
               | None -> p)
            | _ -> p)
          ps
      in
      if !given then Some ps' else None
  | _ -> None

(* ── Accumulator invariants (design specs/2026-10-18-fold-accumulator-
   invariants-design.md, phase 1) ─────────────────────────────────────────

   [peel_lambda]: a curried lambda `fn a -> fn x -> body` passed where the
   callee's parameter is an arrow chain of [chain] domains (`Enum.fold`'s
   `b -> a -> b`, which it calls as `f(acc)(x)`) is read as the
   [chain]-parameter lambda `fn (a, x) -> body` (§3.3): applying the whole
   chain returns [body], with every parameter bound in order.  [Some (all,
   inner)] only when nested lambdas add up to EXACTLY [chain] parameters and
   their non-wildcard names are distinct (a repeated name would make an outer
   position's fact land on the inner binder); [None] otherwise, and the
   lambda is checked as written. *)
let peel_lambda (chain : int) (ps : A.param list) (body : A.expr) : (A.param list * A.expr) option =
  let rec go acc body =
    if List.length acc >= chain then (acc, body)
    else
      match body with
      | A.ELam ((_ :: _ as ps'), b, _) | A.EBlock ([ A.ELam ((_ :: _ as ps'), b, _) ], _) ->
        go (acc @ ps') b
      | _ -> (acc, body)
  in
  if List.length ps >= chain then None
  else
    let all, inner = go ps body in
    let names =
      List.filter (( <> ) "_") (List.map (fun (p : A.param) -> p.A.param_name.A.txt) all)
    in
    if List.length all = chain && List.length (List.sort_uniq compare names) = List.length names
    then Some (all, inner)
    else None

(* A lambda parameter with every refinement in its annotation erased, at any
   depth (an element slot too: [cont_add_params] would otherwise assume it). *)
let erase_param_refinements (p : A.param) : A.param =
  let rec erase (t : A.ty) : A.ty =
    match t with
    | A.TyRefine (t, _, _) -> erase t
    | A.TyLinear (l, t) -> A.TyLinear (l, erase t)
    | A.TyCon (c, ts) -> A.TyCon (c, List.map erase ts)
    | A.TyArrow (a, b) -> A.TyArrow (erase a, erase b)
    | A.TyTuple ts -> A.TyTuple (List.map erase ts)
    | A.TyRecord fs -> A.TyRecord (List.map (fun (n, t) -> (n, erase t)) fs)
    | t -> t
  in
  match p.A.param_ty with
  | Some t when ty_has_refinement t -> { p with A.param_ty = Some (erase t) }
  | _ -> p

(* Does [e] contain a `let?` / `let*` anywhere?  Their early exit (the `Err`
   short-circuit, the `flat_map` callback) is not one of [tails]' return
   positions, so a step using one has a return value nobody checks (§4). *)
let has_early_exit (e : A.expr) : bool =
  let found = ref false in
  iter_all (function A.ELetQ _ | A.ELetStar _ -> found := true | _ -> ()) e;
  !found

(* The invariant hypothesis (§2.1, §3.2): the parameters of the lambda passed
   as argument [i] (already peeled, [ps]) whose arrow-chain domain is EXACTLY
   a type variable [v] demanded in [pairs] assume that demand.
   - A scalar demand [Refined d] becomes the parameter's annotation, spelled
     with the parameter's own name as the binder (a wildcard sibling binding
     `_` would otherwise retire a default-binder fact, as in
     [lambda_domain_params]).
   - A container demand [Container e] (phase 2: a list-building
     accumulator, `fn (acc, x) -> Cons(x, acc)` under `List({Int | _ > 0})`)
     becomes a container-env entry [(name, e)] for the caller to
     add after the parameters are bound: the element-refined accumulator
     `b := List({Int | …})`, by the same induction (§2.2: every `b` the
     callee hands the step is a value it already held, so it met the
     demand).
   [Ok (ps', entries, used)]: [used] when some parameter got either.
   [Error why] declines the hypothesis for the whole lambda (the tails are
   then checked without it):

   - a receiving parameter carrying its own refinement annotation: two facts
     for one name.  Phase 4 reads a scalar one as the invariant itself
     ([annotated_acc_of]), calling this over the arguments with it ERASED;
     every other own annotation (a container one, a shape phase 4 declines)
     reaches here and declines;
   - the body contains `let?` / `let*` ([has_early_exit]);
   - a lambda parameter's name is free in a demand it would assume (other than
     a scalar demand's own binder): read inside the lambda, the demand would
     name the parameter, not the caller's value (f10's shape; [discharge_pairs]'s
     capture guard covers the demand on the RESULT, this one the demand on
     every hypothesised parameter, which differ when two variables are
     demanded at once).  For a container demand every slot predicate counts
     ([elem_entry_mentions]: a slot's binder is its element, never a lambda
     parameter, so nothing is exempt).

   Only the caller may decide this is sound: [pairs] must be variables the
   callee is parametric in (P1/P2) and EVERY source of each must be
   discharged ([discharge_pairs]); the hypothesis is the induction step of
   §2.2's argument, never a fact on its own. *)
let invariant_params (sg : fn_sig) (i : int) (pairs : (string * elem) list) (ps : A.param list)
    (body : A.expr)
  : (A.param list * (string * entry) list * bool, string) result =
  match Option.join (List.nth_opt sg.param_tys i) with
  | None -> Ok (ps, [], false)
  | Some t ->
    let doms, _ = arrow_chain t in
    if List.length doms <> List.length ps then Ok (ps, [], false)
    else
      let hyp (dom : A.ty) =
        match strip_ty dom with A.TyVar v -> List.assoc_opt v.A.txt pairs | _ -> None
      in
      let targets =
        List.filter_map
          (fun ((p : A.param), dom) ->
            match hyp dom with Some d when p.A.param_name.A.txt <> "_" -> Some (p, d) | _ -> None)
          (List.combine ps doms)
      in
      let names =
        List.filter (( <> ) "_") (List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps)
      in
      let own_refined ((p : A.param), _) =
        match p.A.param_ty with Some pt -> ty_has_refinement pt | None -> false
      in
      let shadowing ((_ : A.param), (d : elem)) =
        match d with
        | Refined (b0, q, _) -> List.find_opt (fun n -> n <> b0 && expr_mentions [ n ] q) names
        | Container e -> List.find_opt (fun n -> elem_entry_mentions [ n ] e) names
      in
      if targets = [] then Ok (ps, [], false)
      else
        match List.find_opt own_refined targets with
        | Some (p, _) ->
          Error
            (Printf.sprintf "its parameter `%s` carries its own refinement annotation"
               p.A.param_name.A.txt)
        | None ->
          if has_early_exit body then Error "its body uses `let?` or `let*`"
          else (
            match List.find_map shadowing targets with
            | Some n ->
              Error
                (Printf.sprintf "its parameter `%s` shadows a name the demanded refinement mentions" n)
            | None ->
              let used = ref false in
              let entries = ref [] in
              let ps' =
                List.map
                  (fun (p : A.param) ->
                    match List.assq_opt p targets, p.A.param_ty with
                    | Some (Refined (b0, q, srt)), (None | Some (A.TyCon _)) ->
                      let x = p.A.param_name.A.txt in
                      let q' =
                        if b0 = x then q
                        else subst_params [ (b0, A.EVar { A.txt = x; A.span = A.dummy_span }) ] q
                      in
                      (match ty_of_refined (x, q', srt) with
                       | Some ty -> used := true; { p with A.param_ty = Some ty }
                       | None -> p)
                    | Some (Container e), (None | Some (A.TyCon _)) ->
                      used := true;
                      entries := (p.A.param_name.A.txt, e) :: !entries;
                      p
                    | _ -> p)
                  ps
              in
              Ok (ps', List.rev !entries, !used))

(* ── The annotated accumulator (design 2026-10-18 fold-accumulator
   invariants, phase 4, option iii) ──────────────────────────────────────
   `g(…, fn (acc : {T | I}, x) -> step)` where [g]'s declared return is a
   bare type variable [b] and [acc]'s arrow-chain domain is exactly [b]: the
   annotation states the invariant [I] directly.  It is checked as the
   phase-1 judgment with [I] for the demand (base: every source of [b] meets
   [I]; step: [I] of every parameter typed [b] gives [I] of the result), by
   the same [discharge_pairs] on the arguments with the annotation ERASED
   (so [invariant_params] hypothesises [I] rather than declining on an own
   annotation).  [annotated_acc_of] only finds the shape; the gates are:

   - [g] resolves to a top-level definition, parametric in [b] (P1/P2,
     [parametric_ok]) and not taken on trust ([invariant_callee_ok]);
   - exactly one lambda argument has a [b]-typed parameter carrying a
     refinement, exactly one such parameter, a scalar one
     ([refined_param_ty]); a second annotated [b] parameter, a container or
     nested annotation, or a wildcard declines (the annotation stays inert,
     as before phase 4);
   - the lambda is one no pass site obliges ([pass_site_obligation] is
     [None]): a one-parameter lambda at a type-variable domain is already
     checked there (contravariantly, and reported), and that rule wins.

   The element parameter's own annotation (`fn (acc, x : {Int | _ > 0})`)
   is not an invariant of anything: it is not [b]-typed, stays erased in the
   discharge ([lambda_ok]) and unassumed in the walk, exactly as before. *)
type annotated_acc =
  { aa_arg : int  (* the lambda's argument position *)
  ; aa_lam : A.expr  (* the lambda, as written *)
  ; aa_param : A.param  (* the annotated parameter, as written *)
  ; aa_var : string  (* the type variable its domain is *)
  ; aa_inv : string * A.expr * string option  (* I *)
  ; aa_args : A.expr list  (* the arguments, that one annotation erased *)
  }

let annotated_acc_of (ctx : rctx) defs (cb : cbenv) ~(span : A.span) (g : string) (sg : fn_sig)
    (args : A.expr list) : annotated_acc option =
  if resolve_key ctx g = None || List.length sg.param_tys <> List.length args then None
  else
    match Option.map strip_ty sg.ret_ty with
    | Some (A.TyVar bv) when parametric_ok ctx g [ bv.A.txt ] && invariant_callee_ok ctx g ->
      let b = bv.A.txt in
      let refined (p : A.param) =
        match p.A.param_ty with Some pt -> ty_has_refinement pt | None -> false
      in
      (* Per lambda argument: [`None] (nothing annotated at a [b] position),
         [`One c] or [`Bad] (an annotated [b] position the rule declines). *)
      let per_arg =
        List.mapi
          (fun i a ->
            match a, Option.join (List.nth_opt sg.param_tys i) with
            | A.ELam (ps, body, _), Some t ->
              let doms, _ = arrow_chain t in
              let chain = List.length doms in
              let all =
                if List.length ps = chain then Some ps
                else Option.map fst (peel_lambda chain ps body)
              in
              (match all with
               | Some all when List.length all = chain ->
                 let at_b =
                   List.filter_map
                     (fun ((p : A.param), dom) ->
                       match strip_ty dom with
                       | A.TyVar v when v.A.txt = b && refined p -> Some p
                       | _ -> None)
                     (List.combine all doms)
                 in
                 (match at_b with
                  | [] -> `None
                  | [ p ] ->
                    let obliged =
                      match callable_sig_of_actual ctx defs cb a with
                      | Some (_, gsg) -> pass_site_obligation ~inline_lambda:true sg i gsg ~span <> None
                      | None -> false
                    in
                    (match refined_param_ty p.A.param_ty with
                     | Some r when p.A.param_name.A.txt <> "_" && not obliged ->
                       let erased = erase_param_refinements p in
                       (* The same parameter, wherever the peel found it. *)
                       let rec erase_in (e : A.expr) =
                         match e with
                         | A.ELam (qs, body, sp) ->
                           if List.memq p qs then
                             A.ELam (List.map (fun q -> if q == p then erased else q) qs, body, sp)
                           else A.ELam (qs, erase_in body, sp)
                         | A.EBlock ([ inner ], sp) -> A.EBlock ([ erase_in inner ], sp)
                         | e -> e
                       in
                       `One
                         { aa_arg = i; aa_lam = a; aa_param = p; aa_var = b; aa_inv = r
                         ; aa_args = List.mapi (fun j x -> if j = i then erase_in x else x) args }
                     | _ -> `Bad)
                  | _ -> `Bad)
               | _ ->
                 if List.exists refined ps then `Bad else `None)
            | _ -> `None)
          args
      in
      if List.exists (function `Bad -> true | _ -> false) per_arg then None
      else (
        match List.filter_map (function `One c -> Some c | _ -> None) per_arg with
        | [ c ] -> Some c
        | _ -> None)
    | _ -> None

(* The annotated accumulator's obligation, on the parameter's name: proved,
   or a skip with the accumulator reason [discharge_pairs] classified (an
   error under `cap verified`, like every skip). *)
let record_acc_invariant errctx ~(callee : string) (aa : annotated_acc)
    (v : [ `Proved | `Unproved of Obligation.reason ]) : unit =
  let span = aa.aa_param.A.param_name.A.span in
  let _, q, _ = aa.aa_inv in
  let predicate = pred_str q in
  match v with
  | `Proved ->
    Obligation.record
      { Obligation.span; callee; predicate; verdict = Obligation.Proved; kind = Obligation.Precondition; inst = None }
  | `Unproved reason ->
    Obligation.record
      { Obligation.span; callee; predicate; verdict = Obligation.Skipped reason
      ; kind = Obligation.Precondition; inst = None };
    if !strict_verified then
      Err.error ~code:Err.Code.refinement_unverified errctx ~span
        (Printf.sprintf
           "`cap verified` module: cannot verify the accumulator invariant `%s` annotated on `%s` \
            (passed to `%s`) (%s: %s)\n\
            note: make the initial value meet it and every step preserve it, or remove the \
            annotation (or `cap verified`)"
           predicate aa.aa_param.A.param_name.A.txt callee (Obligation.reason_name reason)
           (Obligation.reason_detail reason))

(* A skip filed by the demand-driven element rule ([demand_flow]), with its
   own reason so `--refine-report` counts it apart from a plain unreflectable
   container; escalated under `cap verified` like every skip. *)
let record_param_skip errctx ~(span : A.span) ~(callee : string) ~(predicate : string)
    ~(reason : Obligation.reason) : unit =
  Obligation.record
    { Obligation.span; callee; predicate; verdict = Obligation.Skipped reason
    ; kind = Obligation.Precondition; inst = None };
  if !strict_verified then
    Err.error ~code:Err.Code.refinement_unverified errctx ~span
      (Printf.sprintf
         "`cap verified` module: cannot verify element refinement `%s` on `%s` (%s: %s)\n\
          note: make every argument the call builds its elements from meet the refinement, \
          or remove `cap verified` from this module"
         predicate callee (Obligation.reason_name reason) (Obligation.reason_detail reason))

(* A predicate to name in a skip for a whole container entry: the first
   refined slot's, at any depth. *)
let rec first_slot_pred (slots : elem option list) : string =
  match slots with
  | [] -> "<element refinement>"
  | Some (Refined (_, p, _)) :: _ -> pred_str p
  | Some (Container inner) :: rest ->
    (match first_slot_pred inner.slots with "<element refinement>" -> first_slot_pred rest | s -> s)
  | None :: rest -> first_slot_pred rest

(* ── Abstract refinements at a call (design 2026-09-20 §3) ─────────────────
   [abstract_return_slot fd] is [fd]'s return element slot when it applies
   one of [fd]'s abstract refinements: `List({a | p(_)})`, `List({a |
   !p(_)})`, `List(Int[p])`, possibly under a refinement of the container
   itself.  Read from the declared type directly: [elem_refinement] admits
   such a slot only inside [fd]'s own walk ([abstract_tyvar_slot]), and this
   is asked at its call sites.

   Leftovers design 2026-10-18 §3.2: the slot is `C({τ | S})` where
   - [C] is a registered one-parameter container;
   - [τ] is a type variable ([`Tyvar]: the element sort is the demand's or
     the argument's) or a scalar base with an SMT sort ([`Concrete s]: `Int`,
     `Bool`, `Float`, `String`, a registered ADT, the sort [refined_param_ty]
     gives it);
   - [S] applies exactly one of the callee's abstract refinements [abs], only
     as `p(binder)`, possibly under `&&`, `||` and `not`, and is otherwise
     closed over its binder (ordinary vocabulary over the element).
   [Some (Error why)]: the slot applies one of [abs] in a shape not read here
   (two of them, `p(_) == false`, a computed argument, a base with no sort,
   a mention of another name).  [None]: the slot applies none of [abs]. *)
type abstract_slot = {
  sl_container : string;
  sl_binder : string;     (* the slot's binder, `_` when unnamed *)
  sl_pred : A.expr;       (* [S], in the callee's namespace *)
  sl_abs : string;        (* the one abstract refinement [S] applies *)
  sl_base : [ `Tyvar | `Concrete of string option ];
}

let abstract_slot_of_ty ~(abs : string list) (t : A.ty) : (abstract_slot, string) result option =
  let rec strip (t : A.ty) =
    match unlinear t with
    | A.TyRefine ((A.TyCon _ as base), _, _) -> strip base
    | t -> t
  in
  match strip t with
  | A.TyCon ({ A.txt = c; _ }, [ arg ]) when abs <> [] && is_container_type c ->
    (match unlinear arg with
     | A.TyRefine (base, b, s) ->
       let used =
         List.sort_uniq compare
           (List.filter_map
              (fun (n, _, _) -> if List.mem n abs then Some n else None)
              (Refine_abstract.applications s))
       in
       let bn = binder_name b in
       (match used with
        | [] -> None
        | _ :: _ :: _ ->
          Some (Error (Printf.sprintf "its element refinement `%s` applies more than one abstract refinement" (pred_str s)))
        | [ p ] ->
          let base_sort =
            match unlinear base with
            | A.TyVar _ -> Some `Tyvar
            | _ -> Option.map (fun (_, _, srt) -> `Concrete srt) (refined_param_ty (Some arg))
          in
          (match base_sort with
           | None ->
             Some (Error (Printf.sprintf "its element refinement `%s` is over a type with no SMT sort here" (pred_str s)))
           | Some _ when not (Refine_abstract.slot_mentions_only_applied [ p ] bn s) ->
             Some
               (Error
                  (Printf.sprintf
                     "its element refinement `%s` uses `%s` other than as `%s(_)` under `&&`, `||` and `!`"
                     (pred_str s) p p))
           | Some sl_base ->
             let tt = A.ELit (A.LitBool true, A.dummy_span) in
             let rest = Refine_abstract.subst_abstract ~subst:subst_params p ("$v", tt) s in
             if classify_pred bn [] rest <> Closed then
               Some
                 (Error
                    (Printf.sprintf "its element refinement `%s` mentions a name other than its binder"
                       (pred_str s)))
             else
               Some
                 (Ok
                    { sl_container = canonical_type_name c; sl_binder = bn; sl_pred = s; sl_abs = p
                    ; sl_base })))
     | _ -> None)
  | _ -> None

(* [~component:i]: the slot of component [i] of a TUPLE return (leftovers
   design 2026-10-18 §5.3); without it a tuple return has no slot. *)
let abstract_return_slot ?component (fd : A.fn_def) : (abstract_slot, string) result option =
  let rec strip (t : A.ty) = match unlinear t with A.TyRefine (b, _, _) -> strip b | t -> t in
  let ret =
    match component, fd.A.fn_ret_ty with
    | None, t -> t
    | Some i, Some t -> (match strip t with A.TyTuple ts -> List.nth_opt ts i | _ -> None)
    | Some _, None -> None
  in
  Option.bind ret (abstract_slot_of_ty ~abs:(Refine_abstract.names ~is_known:known_predicate_fn fd))

(* [inst(S, p ↦ (y, q))] over [y]: the slot's binder renamed to [y] (the slot
   is closed over its binder, so this captures nothing), then every `p(v)`
   replaced by [q[y := v]] (§3.2). *)
let instantiate_slot (sl : abstract_slot) ((y, q) : string * A.expr) : A.expr =
  let v = A.EVar { A.txt = y; A.span = A.dummy_span } in
  let s = subst_params [ (sl.sl_binder, v); ("_", v) ] sl.sl_pred in
  Refine_abstract.subst_abstract ~subst:subst_params sl.sl_abs (y, q) s

(* Is the slot exactly `p(_)` (today's shape, whose messages stay as they were)? *)
let slot_is_exact (sl : abstract_slot) : bool =
  match sl.sl_pred with
  | A.EApp (A.EVar { A.txt; _ }, [ A.EVar _ ], _) -> txt = sl.sl_abs
  | _ -> false

(* A binder spelled twice in one parameter list (`fn (x, x) -> …`, `fn k ->
   fn k -> …`, `fn two(a : Int, a : Int)`), other than `_`: no positional
   substitution can say which actual the body's [x] means — the interpreter
   binds an uncurried lambda's FIRST `x`, compiled code the last, and a
   curried chain's inner one shadows (review C3) — so every reading over such
   a list declines. *)
let duplicate_binder (xs : string list) : string option =
  let rec go seen = function
    | [] -> None
    | "_" :: rest -> go seen rest
    | x :: rest -> if List.mem x seen then Some x else go (x :: seen) rest
  in
  go [] xs

(* A named callable as an abstract refinement's instantiation (phase 3), and
   a helper call inside a lambda body (leftovers phase A): its proved return
   `{Bool | _ == e}` (either orientation) over its parameters, as
   [(params, e)].  [sig_of] must return only PROVED returns — [callee_sig]
   does (an unproved postcondition never reaches a caller; probe r5,
   2026-10-07) — so an assumed-but-unproved contract can never instantiate
   [p].  A callback parameter's signature names its parameter
   [callback_param_name] and its return was rewritten over it
   ([callback_sig_of_ty]), so it needs no special case.

   [e] must be vocabulary over the parameters alone (design 2026-10-18 §2.4
   C3): no mention of the result binder (or `_`), so `b == e` really defines
   the result, and no application of anything the checker does not reflect,
   so substituting it into a lambda's reading never smuggles an opaque call
   into [q].

   The third component is the callee's PRECONDITIONS, one per refined
   parameter, each rewritten over the parameter names (a literally `true` one
   is dropped).  `g(x⃗) = e` was proved only under them, so outside them
   [g] may return anything: a caller must discharge each one wherever it
   relies on the equality (review of a37092c83: `weird(a : {Int | _ > 0}) :
   {Bool | _ == (a > 0)} do true end` read as `y > 0` for every `y`). *)
let named_predicate_n (sig_of : string -> fn_sig option) (g : string)
  : (string list * A.expr * A.expr list) option =
  match sig_of g with
  | Some
      { param_names = ns
      ; ret = Some (b, A.EApp (A.EVar { A.txt = "=="; _ }, [ l; r ], _))
      ; ret_sort
      ; refined
      ; _
      }
    when ret_sort = Some bool_sort && ns <> [] && duplicate_binder ns = None ->
    let pres =
      List.filter_map
        (fun (rp : rparam) ->
          match List.nth_opt ns rp.idx, rp.pred with
          | _, A.ELit (A.LitBool true, _) -> None
          | Some n, pred ->
            let v = A.EVar { A.txt = n; A.span = A.dummy_span } in
            Some (subst_params [ (rp.binder, v); ("_", v) ] pred)
          (* A refined parameter we cannot name: never assume it holds. *)
          | None, _ -> Some (A.ELit (A.LitBool false, A.dummy_span)))
        refined
    in
    let is_b = function A.EVar { A.txt; _ } -> txt = b || txt = "_" | _ -> false in
    let e = if is_b l then Some r else if is_b r then Some l else None in
    (* An abstract refinement of the function being checked is reflected too
       (as the uninterpreted `$abs_p`, [current_abstracts]): a callback
       parameter `pred : a -> Bool[p]` reads as `p($cb_arg)`, which is how a
       definition passes its own `p` on (design §0, D1 delegation; §5.5's
       accumulator helper).  Phase A's C3 check rejected it, which silently
       turned D1 from proved into uninstantiated. *)
    let rec reflected (e : A.expr) =
      match e with
      | A.EApp (A.EVar { A.txt = f; _ }, (_ :: _ as args), _) when List.mem f !current_abstracts ->
        List.for_all reflected args
      | A.EApp (A.EVar { A.txt = f; _ }, args, _) -> known_predicate_fn f && List.for_all reflected args
      | A.EApp _ -> false
      | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) -> List.for_all reflected es
      | A.EAnnot (e, _, _) | A.EField (e, _, _) -> reflected e
      | _ -> true
    in
    Option.bind e (fun e ->
        (* A binder name no parameter can have: [classify_pred] then counts a
           mention of [b] or `_` as foreign, which is C3. *)
        match classify_pred "$no_result_binder" ns e with
        | (Closed | Relational _)
          when (not (List.mem b ns))
               && (not (Refine_scope.expr_mentions_free b e))
               && (not (Refine_scope.expr_mentions_free "_" e))
               && reflected e ->
          Some (ns, e, pres)
        | _ -> None)
  | _ -> None

(* ── Reading a lambda body as a predicate (design 2026-10-18 §2) ──────────
   [inline_bool_body] translates the body of the lambda passed for an
   abstract refinement into ordinary vocabulary [r] with `cb(y) = r(y)` for
   every [y] — each arm an EQUIVALENCE, never an implication, because the
   instantiation is assumed of kept elements (and, under a future `!p`, its
   negation of rejected ones).  [Error construct] names what it declined.

   - vocabulary (operators, measures, testers, constant functions) is
     itself, its arguments read recursively;
   - `if c do t else e end`, and `match s do true -> t  false -> e end`
     (either order, or one Bool arm then `_`; no guards), in a Bool position
     only, read as `(c && t) || (!c && e)`;
   - a call `g(a⃗)` resolves as §2.2 says, the first hit deciding: [g] one
     of the enclosing lambda's own parameters declines; a `let`-bound lambda
     ([local_lambda], the shadow-disciplined [lets] channel at the call) is
     β-reduced; otherwise [named] (a proved `{Bool | _ == e}` over [g]'s
     parameters) has its actuals substituted; otherwise it declines.
     Actuals are read first (C6), substitution is simultaneous (C2,
     [subst_params]), and a let-bound lambda that names itself (C5) or
     mentions anything but its own parameters (its captures) declines.  The
     let-lambda row is the only one that recurses, bounded by
     [inline_depth_max] (§2.3);
   - anything else (a block with `let`, a nested lambda, a computed head)
     declines.

   Alongside the reading it returns the obligations the reading relies on
   ([inline_obligation]): each inlined callee's preconditions at its actuals,
   under the guards that reach the call.  The caller discharges them (or
   declines); it still requires the result to be [Closed] over the lambda's
   parameter (C1). *)
let inline_depth_max = 4

(* An obligation the reading relies on: [ob_pre], a callee's precondition at
   its actuals, must hold whenever the lambda evaluates that call, i.e. under
   [ob_guards] (what `&&`, `||`, `if` and a Bool `match` have already decided
   on the way to it).  Both are in the namespace of the body being read. *)
type inline_obligation = { ob_callee : string; ob_guards : A.expr list; ob_pre : A.expr }

let inline_bool_body ~(named : string -> (string list * A.expr * A.expr list) option)
    ~(local_lambda : string -> A.expr option) ~(binders : string list) (body : A.expr)
  : (A.expr * inline_obligation list, string) result =
  let ( let* ) = Result.bind in
  let var sp s = A.EVar { A.txt = s; A.span = sp } in
  let not_ sp c = A.EApp (var sp "not", [ c ], sp) in
  let is_lit b = function A.ELit (A.LitBool b', _) -> b = b' | _ -> false in
  let and_ sp a b =
    if is_lit true a then b else if is_lit true b then a else A.EApp (var sp "&&", [ a; b ], sp)
  in
  (* (c && t) || (!c && e), dropping a literally-false disjunct: an exact
     equivalence, and it keeps the printed reading short. *)
  let ite sp c t e =
    let l = and_ sp c t and r = and_ sp (not_ sp c) e in
    if is_lit false t then r
    else if is_lit false e then l
    else A.EApp (var sp "||", [ l; r ], sp)
  in
  let rec all f = function
    | [] -> Ok ([], [])
    | x :: xs ->
      let* y, o1 = f x in
      let* ys, o2 = all f xs in
      Ok (y :: ys, o1 @ o2)
  in
  let rec tr ~depth ~bound ~boolctx ~guards (e : A.expr)
    : (A.expr * inline_obligation list, string) result =
    let sub gs b = tr ~depth ~bound ~boolctx:b ~guards:gs in
    match e with
    | A.ELit _ | A.EVar _ -> Ok (e, [])
    | A.EAnnot (inner, t, sp) ->
      let* i, o = tr ~depth ~bound ~boolctx ~guards inner in
      Ok (A.EAnnot (i, t, sp), o)
    | A.EBlock ([ inner ], _) -> tr ~depth ~bound ~boolctx ~guards inner
    | A.EBlock _ -> Error "has a block body with `let` (not read yet)"
    | A.EIf (c, t, f, sp) ->
      if not boolctx then Error "has an `if` whose arms are not Bool"
      else
        let* c, oc = sub guards true c in
        let* t, ot = sub (guards @ [ c ]) true t in
        let* f, ofs = sub (guards @ [ not_ sp c ]) true f in
        Ok (ite sp c t f, oc @ ot @ ofs)
    | A.EMatch (s, branches, sp) ->
      let lit b = function A.PatLit (A.LitBool b', _) -> b = b' | _ -> false in
      let wild = function A.PatWild _ -> true | _ -> false in
      let arms =
        match branches with
        | [ b1; b2 ] when b1.A.branch_guard = None && b2.A.branch_guard = None ->
          let p1 = b1.A.branch_pat and p2 = b2.A.branch_pat in
          if lit true p1 && (lit false p2 || wild p2) then Some (b1.A.branch_body, b2.A.branch_body)
          else if lit false p1 && (lit true p2 || wild p2) then Some (b2.A.branch_body, b1.A.branch_body)
          else None
        | _ -> None
      in
      (match arms with
       | None -> Error "has a `match` that is not on `true`/`false` (without guards)"
       | Some _ when not boolctx -> Error "has a `match` whose arms are not Bool"
       | Some (t, f) ->
         let* c, oc = sub guards true s in
         let* t, ot = sub (guards @ [ c ]) true t in
         let* f, ofs = sub (guards @ [ not_ sp c ]) true f in
         Ok (ite sp c t f, oc @ ot @ ofs))
    (* `&&` / `||` evaluate their right operand only after the left one has
       decided: that is a guard for any precondition on the right. *)
    | A.EApp ((A.EVar { A.txt = ("&&" | "||") as op; _ } as hd), [ a; b ], sp) ->
      let* a, oa = sub guards true a in
      let* b, ob = sub (guards @ [ (if op = "&&" then a else not_ sp a) ]) true b in
      Ok (A.EApp (hd, [ a; b ], sp), oa @ ob)
    | A.EApp ((A.EVar { A.txt = f; _ } as hd), args, sp) when known_predicate_fn f ->
      let boolctx = List.mem f [ "&&"; "||"; "not" ] in
      let* args, o = all (sub guards boolctx) args in
      Ok (A.EApp (hd, args, sp), o)
    | A.EApp (A.EVar { A.txt = g; _ }, args, _) ->
      if List.mem g bound then Error (Printf.sprintf "calls its own parameter `%s`" g)
      else
        (match local_lambda g with
         | Some (A.ELam (prms, lbody, _) as lam) ->
           let zs = List.map (fun (p : A.param) -> p.A.param_name.A.txt) prms in
           if List.length zs <> List.length args then
             Error (Printf.sprintf "calls `%s` with the wrong number of arguments" g)
           else if duplicate_binder zs <> None then
             Error
               (Printf.sprintf "calls `%s`, a `let`-bound lambda that binds `%s` twice" g
                  (Option.get (duplicate_binder zs)))
           else if Refine_scope.expr_mentions_free g lam then
             Error (Printf.sprintf "calls `%s`, a `let`-bound lambda that names itself" g)
           else if depth >= inline_depth_max then
             Error
               (Printf.sprintf "calls `%s`: inlining it would exceed the depth bound (%d)" g
                  inline_depth_max)
           else
             let* args, oa = all (sub guards false) args in
             (* The lambda's body is read in ITS namespace (its own guards
                start empty), then moved into ours with its obligations. *)
             let* r, ol = tr ~depth:(depth + 1) ~bound:zs ~boolctx ~guards:[] lbody in
             (match classify_pred "$no_binder" zs r with
              | Unusable ->
                Error
                  (Printf.sprintf "calls `%s`, a `let`-bound lambda that mentions a name besides its parameters" g)
              | Closed | Relational _ ->
                let env = List.combine zs args in
                let move (o : inline_obligation) =
                  { o with
                    ob_guards = guards @ List.map (subst_params env) o.ob_guards
                  ; ob_pre = subst_params env o.ob_pre }
                in
                Ok (subst_params env r, oa @ List.map move ol))
         | _ ->
           (match named g with
            | Some (xs, e, pres) when List.length xs = List.length args ->
              let* args, oa = all (sub guards false) args in
              let env = List.combine xs args in
              let ours =
                List.map
                  (fun pre -> { ob_callee = g; ob_guards = guards; ob_pre = subst_params env pre })
                  pres
              in
              Ok (subst_params env e, oa @ ours)
            | _ -> Error (Printf.sprintf "calls `%s`, whose result is not reflected there" g)))
    | A.EApp _ -> Error "calls a computed function"
    | A.ETuple (es, sp) ->
      let* es, o = all (sub guards false) es in
      Ok (A.ETuple (es, sp), o)
    | A.ECon (c, es, sp) ->
      let* es, o = all (sub guards false) es in
      Ok (A.ECon (c, es, sp), o)
    | A.EAtom (a, es, sp) ->
      let* es, o = all (sub guards false) es in
      Ok (A.EAtom (a, es, sp), o)
    | A.EField (r, n, sp) ->
      let* r, o = sub guards false r in
      Ok (A.EField (r, n, sp), o)
    | A.ELam _ -> Error "returns a lambda"
    | _ -> Error "has a construct that is not read as a predicate"
  in
  tr ~depth:0 ~bound:binders ~boolctx:true ~guards:[] body

(* The lambda body as the user wrote it, for a too-weak message that also
   prints its reading (§2.5).  Best-effort, like [pred_str]. *)
let rec lambda_src_str (e : A.expr) : string =
  match e with
  | A.EBlock ([ e ], _) -> lambda_src_str e
  | A.EIf (c, t, f, _) ->
    Printf.sprintf "if %s do %s else %s end" (lambda_src_str c) (lambda_src_str t) (lambda_src_str f)
  | A.EMatch (s, bs, _) ->
    let pat = function
      | A.PatLit (A.LitBool b, _) -> string_of_bool b
      | A.PatWild _ -> "_"
      | _ -> "…"
    in
    Printf.sprintf "match %s do %s end" (lambda_src_str s)
      (String.concat "  "
         (List.map (fun b -> pat b.A.branch_pat ^ " -> " ^ lambda_src_str b.A.branch_body) bs))
  | _ -> pred_str e

(* A reading of [inline_bool_body], parenthesised where [pred_str]'s flat
   rendering would be ambiguous (`!y > 0`, an `||` under `&&`). *)
let rec reading_str (e : A.expr) : string =
  let is_binop = function
    | A.EApp (A.EVar { A.txt = ("&&" | "||" | ">=" | "<=" | ">" | "<" | "==" | "!="); _ }, [ _; _ ], _) -> true
    | _ -> false
  in
  match e with
  | A.EApp (A.EVar { A.txt = "||"; _ }, [ a; b ], _) -> reading_str a ^ " || " ^ reading_str b
  | A.EApp (A.EVar { A.txt = "&&"; _ }, [ a; b ], _) ->
    let side = function
      | A.EApp (A.EVar { A.txt = "||"; _ }, [ _; _ ], _) as x -> "(" ^ reading_str x ^ ")"
      | x -> reading_str x
    in
    side a ^ " && " ^ side b
  | A.EApp (A.EVar { A.txt = "not"; _ }, [ a ], _) ->
    if is_binop a then "!(" ^ reading_str a ^ ")" else "!" ^ reading_str a
  | _ -> pred_str e

(* What the actual at [p]'s definer position instantiates it to (§3.1), as
   [(param, predicate)], or why not:
   - an inline one-parameter lambda whose body [inline_bool_body] reads
     exactly, closed over its parameter (`fn y -> g(y)`, eta, is the
     one-argument instance of its proved-contract row);
   - a `let`-bound lambda ([local_lambda], from the [lets] channel), read as
     the lambda itself;
   - a name that [named] resolves: a named function or a callback parameter
     with a proved `{Bool | _ == e}` return over one parameter (phase 3). *)
(* The lambda a `let` bound [f] to, from the [lets] channel (shadow-
   disciplined, so a rebinding of [f] has retired it). *)
let local_lambda_of (lets : launder) (f : string) : A.expr option =
  match List.assoc_opt f lets with Some (A.ELam _ as l) -> Some l | _ -> None

(* The definer's domain refinement (`keep : ({v : Int | v > 0}) -> Bool[p]`)
   as [(binder, predicate)]: what the combinator promises of every value it
   applies the callback to.  [None] (no refinement, or a shape not read
   here) is the fact `true`. *)
let definer_domain (fd : A.fn_def) (p : string) : (string * A.expr) option =
  let rec strip (t : A.ty) =
    match t with A.TyLinear (_, t) -> strip t | A.TyTuple [ t ] -> strip t | t -> t
  in
  match Refine_abstract.definer_index ~is_known:known_predicate_fn fd p with
  | None -> None
  | Some i ->
    (match List.nth_opt (sig_of_fn fd).param_tys i with
     | Some (Some t) ->
       (match strip t with
        | A.TyArrow (d, _) ->
          (match strip d with
           | A.TyRefine (_, b, pred) -> Some (binder_name b, pred)
           | _ -> None)
        | _ -> None)
     | _ -> None)

(* The value names a predicate mentions: every [EVar] outside an
   application head, other than [binder], `_` and the set literal — the
   names [classify_pred binder [] e] objects to, for a decline's wording and
   for the capture rule below. *)
let pred_value_names (binder : string) (e : A.expr) : string list =
  let acc = ref [] in
  let rec go (e : A.expr) =
    match e with
    | A.EVar { A.txt; _ } ->
      if txt <> binder && txt <> "_" && txt <> Refine_encode.set_empty_literal && not (List.mem txt !acc)
      then acc := txt :: !acc
    | A.EApp (A.EVar _, args, _) -> List.iter go args
    | A.EApp (f, args, _) -> go f; List.iter go args
    | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) -> List.iter go es
    | A.EField (r, _, _) | A.EAnnot (r, _, _) -> go r
    | _ -> ()
  in
  go (Refine_encode.mark_set_empty e);
  List.rev !acc

(* R2's [~stable] at a call walked under [ctx]: a name some enclosing binder
   binds (every binder is immutable). *)
let stable_local (ctx : rctx) (n : string) : bool = List.mem n ctx.locals

(* [~stable]: the names a lambda may CAPTURE (R2, 2026-10-24).  A reading
   [q] that mentions a name other than the lambda's parameter is admitted
   when every such name is written FREE in the lambda itself (not introduced
   by the reader) and [stable] holds of it at the call: an immutable local
   binding of the enclosing scope (a parameter, `let`, lambda parameter or
   arm binder; March has no mutable bindings), so the value the closure
   captured is the value the name denotes wherever the instantiated entry is
   read.  That entry is then RELATIONAL over the caller's scope, exactly as a
   lent `List({Int | _ < n})` is, and its free names are kept as they are:
   nothing substitutes into [q] (the callee's slot is closed over its binder,
   [abstract_slot_of_ty]), so no callee formal can capture them.  Rebinding a
   captured name between the lambda and a use is retired by the channels the
   reading comes through ([lets]: a `let`-bound lambda, or a `let`-bound
   call re-read at its use, retires when any name it mentions rebinds), and
   a return demand naming a rebound parameter is declined before it gets
   here.  Default: nothing is stable (the pre-R2 closedness rule). *)
let instantiate_abstract ?(stable : string -> bool = fun _ -> false)
    ~(named : string -> (string list * A.expr * A.expr list) option)
    ~(local_lambda : string -> A.expr option)
    ~(discharge : y:string -> fact:A.expr -> A.expr -> bool) (fd : A.fn_def) (p : string)
    (args : A.expr list) : (string * A.expr, string) result =
  (* The fact every argument of the callback satisfies, over [y]. *)
  let fact_over y =
    match definer_domain fd p with
    | Some (b, pred) ->
      let v = A.EVar { A.txt = y; A.span = A.dummy_span } in
      subst_params [ (b, v); ("_", v) ] pred
    | None -> A.ELit (A.LitBool true, A.dummy_span)
  in
  (* Each obligation, as `guards ⇒ pre`, must be PROVED from the domain fact
     (one scratch query each); otherwise the reading is not exact. *)
  let undischarged y (obs : inline_obligation list) : inline_obligation option =
    List.find_opt
      (fun (o : inline_obligation) ->
        let sp = A.dummy_span in
        let goal =
          match o.ob_guards with
          | [] -> o.ob_pre
          | g :: gs ->
            let conj = List.fold_left (fun acc x -> A.EApp (A.EVar { A.txt = "&&"; A.span = sp }, [ acc; x ], sp)) g gs in
            A.EApp
              ( A.EVar { A.txt = "||"; A.span = sp }
              , [ A.EApp (A.EVar { A.txt = "not"; A.span = sp }, [ conj ], sp); o.ob_pre ]
              , sp )
        in
        not (classify_pred y [] goal = Closed && discharge ~y ~fact:(fact_over y) goal))
      obs
  in
  let pre_error (o : inline_obligation) =
    Printf.sprintf "calls `%s`, whose precondition `%s` is not known to hold there" o.ob_callee
      (reading_str o.ob_pre)
  in
  (* A callable passed BY NAME: one parameter only, since a bare
     two-parameter name has no one-argument meaning. *)
  let by_name g =
    match named g with
    | Some ([ n ], e, pres) ->
      (match
         undischarged n (List.map (fun pre -> { ob_callee = g; ob_guards = []; ob_pre = pre }) pres)
       with
       | None -> Ok (n, e)
       | Some o -> Error (Printf.sprintf "`%s`, passed for `%s`, %s" g p (pre_error o)))
    | _ ->
      Error
        (Printf.sprintf
           "`%s`, passed for `%s`, has no proved `{Bool | _ == …}` return over one parameter" g p)
  in
  let of_lambda (lam : A.expr) =
    match lam with
    | A.ELam ([ prm ], body, _) ->
      let y = prm.A.param_name.A.txt in
      (* A call is read through [inline_bool_body] or declined: a scope
         predicate does not inline a callee's contract, so an unread call
         would silently drop the assumption and the discharge refute — a
         false "too weak". *)
      (match inline_bool_body ~named ~local_lambda ~binders:[ y ] body with
       | Error w -> Error (Printf.sprintf "the lambda passed for `%s` %s" p w)
       | Ok (r, obs) ->
         let caps = pred_value_names y r in
         let other () =
           Error (Printf.sprintf "the lambda passed for `%s` mentions a name other than its own parameter" p)
         in
         (match List.find_opt (fun n -> not (stable n && Refine_scope.expr_mentions_free n lam)) caps with
          | Some n when Refine_scope.expr_mentions_free n lam ->
            Error
              (Printf.sprintf "the lambda passed for `%s` captures `%s`, which is not a local binding of this call"
                 p n)
          | Some _ -> other ()
          | None when classify_pred y caps r = Unusable -> other ()
          | None ->
            (match undischarged y obs with
             | None -> Ok (y, r)
             | Some o -> Error (Printf.sprintf "the lambda passed for `%s` %s" p (pre_error o)))))
    | A.ELam _ ->
      Error (Printf.sprintf "the lambda passed for `%s` does not take exactly one parameter" p)
    | _ -> Error (Printf.sprintf "the argument passed for `%s` is not a lambda" p)
  in
  match
    Option.bind (Refine_abstract.definer_index ~is_known:known_predicate_fn fd p) (List.nth_opt args)
  with
  | Some (A.ELam _ as lam) -> of_lambda lam
  (* A let-bound lambda first: it shadows a top-level function of the name. *)
  | Some (A.EVar { A.txt = g; _ }) ->
    (match local_lambda g with
     | Some lam when Refine_scope.expr_mentions_free g lam ->
       (* C5: the body's [g] is an OUTER binding, but [lets] would answer
          with this lambda. *)
       Error (Printf.sprintf "`%s`, passed for `%s`, is a `let`-bound lambda that names itself" g p)
     | Some lam -> of_lambda lam
     | None -> by_name g)
  | Some _ ->
    Error
      (Printf.sprintf
         "the argument passed for `%s` is neither a lambda nor a name with a proved predicate contract" p)
  | None -> Error (Printf.sprintf "no argument at the position that defines `%s`" p)

(* Is [goal] (over [y]) PROVED for an arbitrary [y] of [sort] satisfying
   [fact], in the caller's scope?  One query in a scratch ledger, so nothing
   is recorded and no diagnostic escapes; any verdict but [Proved] is
   [false].  [instantiate_abstract]'s [~discharge]. *)
(* What every value a generic callee can hand position [k] of the callable
   it receives as argument [i] is known to satisfy, when that position's
   expected domain is a type variable [t] (`fold_left`'s `b -> a -> b`).  A
   generic function makes no value of [t] itself, so the values it hands
   position [k] come from its other arguments typed exactly [t] or from the
   callable's own results (an induction: what holds of the inputs and is
   preserved by the step holds of every value).  Two answers:
   - the agreed element refinement of [t] ([lambda_domain_facts]), as the
     fold rule and an inline lambda already use it;
   - the callable's OWN refinement [P] at [k] (closed: no other parameter),
     when every argument of type [t] meets [P] and the arrow chain ends in
     [t] only if the callable's proved return implies [P].  Any other
     mention of [t] among the callee's parameters (`List(t)`, `Option(t)`,
     an untyped parameter) declines.
   Before (2026-12-13, the conformance fixture t388), the position was
   `{base | true}`, and `fold_left(ys, 1, keep)` with `keep(a : {Int | _ >
   0}, _x) : {Int | _ > 0}` was reported violated. *)
let scratch_arg_ok (cx : call_ctx) ~(span : A.span) ~(callee : string)
    (r : string * A.expr * string option) (e : A.expr) : bool =
  let sg = elem_sig ~name:"$v" r in
  let rp = List.hd sg.refined in
  let out = ref None in
  let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
  Fun.protect
    ~finally:(fun () ->
      strict_verified := saved_strict;
      unverified_hinted := saved_hinted)
    (fun () ->
      Obligation.with_scratch (fun () ->
          strict_verified := false;
          check_call { cx with errctx = Err.create () } ~span ~callee ~verdict_out:out sg [ e ] rp));
  !out = Some Obligation.Proved

let pass_site_dom_fact (cx : call_ctx) (ctx : rctx) defs (cb : cbenv) (ce : contenv) ~(span : A.span)
    ~(callee : string) (sg : fn_sig) (args : A.expr list) (i : int) (gsg : fn_sig) (k : int)
  : (string * A.expr * string option) option =
  let rec mentions v (t : A.ty) =
    match t with
    | A.TyVar n -> n.A.txt = v
    | A.TyCon (_, ts) | A.TyTuple ts -> List.exists (mentions v) ts
    | A.TyArrow (a, b) -> mentions v a || mentions v b
    | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> mentions v b
    | _ -> true
  in
  match Option.join (List.nth_opt sg.param_tys i) with
  | None -> None
  | Some t ->
    let doms, cod = arrow_chain t in
    match Option.map strip_ty (List.nth_opt doms k) with
    | Some (A.TyVar v) ->
      let tv = v.A.txt in
      (match List.assoc_opt k (lambda_domain_facts ctx defs cb ce callee sg args i) with
       | Some q -> Some q
       | None ->
         match List.find_opt (fun (rp : rparam) -> rp.idx = k) gsg.refined with
         | None -> None
         | Some rp when classify_pred rp.binder [] rp.pred <> Closed -> None
         | Some _ when List.length doms <> List.length gsg.param_names -> None
         | Some rp ->
           let goal = (rp.binder, rp.pred, rp.sort) in
           let others_ok =
             List.for_all
               (fun (j, pt) ->
                 if j = i then true
                 else
                   match pt, List.nth_opt args j with
                   | Some pt, Some e ->
                     (match strip_ty pt with
                      | A.TyVar n when n.A.txt = tv -> scratch_arg_ok cx ~span ~callee goal e
                      | pt -> not (mentions tv pt))
                   | _ -> false)
               (List.mapi (fun j pt -> (j, pt)) sg.param_tys)
           in
           let step_ok () =
             match strip_ty cod with
             | A.TyVar n when n.A.txt = tv ->
               (match gsg.ret with
                | Some (rb, rq) when classify_pred rb [] rq = Closed ->
                  let cx' = { cx with sc = ("$r", (rb, rq, gsg.ret_sort)) :: scope_shadow cx.sc [ "$r" ] } in
                  scratch_arg_ok cx' ~span ~callee goal (A.EVar { A.txt = "$r"; A.span = span })
                | _ -> false)
             | c -> not (mentions tv c)
           in
           if others_ok && step_ok () then Some goal else None)
    | _ -> None

let scratch_implies ~root defs (ctx : rctx) path lets sc re (cb : cbenv) ~(span : A.span)
    ~(callee : string) (sort : string option) ~(y : string) ~(fact : A.expr) (goal : A.expr) : bool =
  match goal with
  | A.ELit (A.LitBool true, _) -> true
  | _ ->
    let sg = elem_sig ~name:"$inl" (y, goal, sort) in
    let rp = List.hd sg.refined in
    let sc' = ("$inl", (y, fact, sort)) :: scope_shadow sc [ "$inl" ] in
    let cx =
      { root; errctx = Err.create (); postcond = postcond_of ~cb ctx defs; path; lets; sc = sc'; re
      ; binds = ctx.binds; demand = None }
    in
    let out = ref None in
    let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
    Fun.protect
      ~finally:(fun () ->
        strict_verified := saved_strict;
        unverified_hinted := saved_hinted)
      (fun () ->
        Obligation.with_scratch (fun () ->
            strict_verified := false;
            check_call cx ~span ~callee ~subject:Element_domain ~verdict_out:out sg
              [ A.EVar { A.txt = "$inl"; A.span = span } ] rp));
    !out = Some Obligation.Proved

(* A call [g(args)] to a combinator whose return is `List({a | p(_)})`, with a
   demand [slots] on its result.  Instantiate `p` from the actual at its
   definer position, then decide `q(v) ⇒ D(v)` for a fresh element `v` — one
   query, in a scratch ledger, so a refutation is reported as too-weak rather
   than as a definite violation (§3.3, decision 9.2).  [None]: [g] declares no
   abstract element return; the caller falls through to [demand_flow]. *)
let abstract_flow ?component ~root defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) ({ slots; _ } : entry) (g : string)
    (args : A.expr list)
  : [ `Proved | `Too_weak of string | `Uninstantiated of string | `Undecided ] option =
  let abs = callee_abstracts ctx g in
  match resolve_key ctx g, slots with
  | Some key, [ Some (Refined demand) ] when abs <> [] ->
    (match Hashtbl.find_opt fn_defs_tbl key with
     | None -> None
     | Some (_, fd) ->
       (match abstract_return_slot ?component fd with
        | Some (Ok sl) when List.mem sl.sl_abs abs ->
          let p = sl.sl_abs in
          let is_known = known_predicate_fn in
          let uninst w = Some (`Uninstantiated w) in
          (* A concrete base (`List(Int[p])`, §3.2) skips the parametric gate
             and §3.4: both are about a TYPE VARIABLE's provenance.  The fact
             comes from the callee's proved body alone, at the declared
             base's sort, never the demand's. *)
          let tyvar = sl.sl_base = `Tyvar in
          (* §7.2: an ASSUMED element return gates on P1 only, and carries no
             conjunction with the input (that would claim the body's
             parametricity, which nothing checked). *)
          let assumed = (not (Hashtbl.mem elem_ret_proved key)) && Hashtbl.mem elem_ret_assumed key in
          if not (Hashtbl.mem elem_ret_proved key || assumed) then
            uninst
              (Printf.sprintf "`%s`'s own body is not proved to return elements satisfying `%s`" g
                 (if slot_is_exact sl then p else pred_str sl.sl_pred))
          else
            (match if tyvar then Refine_abstract.positive_base ~is_known fd p else None with
             | Some a when not ((if assumed then p1_ok else parametric_ok) ctx g [ a ]) ->
               uninst (Printf.sprintf "`%s` is not known to be parametric in `%s`" g a)
             | _ ->
               let esort =
                 match sl.sl_base with `Concrete s -> s | `Tyvar -> (let (_, _, ds) = demand in ds)
               in
               let discharge = scratch_implies ~root defs ctx path lets sc re cb ~span ~callee esort in
               (match
                  instantiate_abstract ~stable:(stable_local ctx) ~named:(named_predicate_n (callee_sig ctx defs cb))
                    ~local_lambda:(local_lambda_of lets) ~discharge fd p args
                with
                | Error w -> uninst w
                | Ok (y, q) ->
                  begin
                    let body = instantiate_slot sl (y, q) in
                    (* §3.4: an element of the result is an element of the
                       input it came from, so the input's own element fact
                       holds of it as well.  Only through the single source
                       the parametric rule traces (gated above), and only a
                       single refined slot.  Conjoined OUTSIDE [inst]: under
                       `!p` substituting `incoming && q` for `p` would give
                       `!(incoming && q)`, far weaker than what holds. *)
                    let body' =
                      match
                        if (not tyvar) || assumed then None
                        else
                          Option.bind (callee_sig ctx defs cb g) (fun sg ->
                              Option.bind (Refine_abstract.positive_base ~is_known fd p) (sources_of sg))
                      with
                      | Some [ Src_elem (j, [ _ ]) ] ->
                        (match
                           Option.bind (List.nth_opt args j) (container_entry_of_expr ctx defs cb ce)
                         with
                         | Some { slots = [ Some (Refined (b0, q0, _)) ]; _ } ->
                           A.EApp
                             ( A.EVar { A.txt = "&&"; A.span = span }
                             , [ subst_params [ (b0, A.EVar { A.txt = y; A.span = span }) ] q0; body ]
                             , span )
                         | _ -> body)
                      | _ -> body
                    in
                    let (dbinder, dpred, _) = demand in
                    let ((_, dpred, dsort) as d) = (dbinder, dpred, esort) in
                    let sg = elem_sig ~name:"$elem" d in
                    let rp = List.hd sg.refined in
                    let sc' = ("$elem", (y, body', dsort)) :: scope_shadow sc [ "$elem" ] in
                    let cx =
                      { root; errctx = Err.create (); postcond = postcond_of ~cb ctx defs; path; lets
                      ; sc = sc'; re; binds = ctx.binds; demand = None }
                    in
                    let out = ref None in
                    let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
                    Fun.protect
                      ~finally:(fun () ->
                        strict_verified := saved_strict;
                        unverified_hinted := saved_hinted)
                      (fun () ->
                        Obligation.with_scratch (fun () ->
                            strict_verified := false;
                            (* [~goal_scope_facts] for a reading that
                               CAPTURES (R2): [$elem]'s fact (`y < k`) is
                               then in the caller's namespace, and `k`'s own
                               scope fact is what discharges the demand.  A
                               closed reading keeps the pre-R2 query. *)
                            check_call cx ~span ~callee ~subject:Element_domain
                              ~goal_scope_facts:(pred_value_names y q <> []) ~verdict_out:out sg
                              [ A.EVar { A.txt = "$elem"; A.span = span } ] rp));
                    match !out with
                    | Some Obligation.Proved -> Some `Proved
                    | Some Obligation.Violated ->
                      Some
                        (`Too_weak
                          (let source =
                             (* Name what the user wrote: a named predicate
                                or callback by its name, a lambda as itself. *)
                             match
                               Option.bind
                                 (Refine_abstract.definer_index ~is_known:known_predicate_fn fd p)
                                 (List.nth_opt args)
                             with
                             | Some (A.EVar { A.txt = g; _ }) ->
                               Printf.sprintf "`%s` (`%s`)" g (pred_str q)
                             | Some (A.ELam ([ _ ], src, _)) ->
                               (* §2.5: print the lambda as written and, when
                                  the reader rewrote it, what it was read as. *)
                               let written = lambda_src_str src in
                               if written = pred_str q then Printf.sprintf "`fn %s -> %s`" y written
                               else
                                 Printf.sprintf "`fn %s -> %s` (read as `%s`)" y written
                                   (reading_str q)
                             | _ -> Printf.sprintf "`fn %s -> %s`" y (pred_str q)
                           in
                           (* A generalized slot (`!p(_)`) names the slot and
                              what it became, which is what was assumed. *)
                           let source =
                             if slot_is_exact sl then source
                             else
                               Printf.sprintf "%s, in the element slot `%s` (read as `%s`)," source
                                 (pred_str sl.sl_pred) (reading_str body)
                           in
                           Printf.sprintf "%s does not imply `%s`" source (pred_str dpred)))
                    | _ -> Some `Undecided
                  end))
        | _ -> None))
  | _ -> None

(* Record an [abstract_flow] verdict at the demanding call; escalate a skip
   under `cap verified` the way [record_param_skip] does.  Returns whether the
   demand was proved, as [check_elements]' arms do. *)
let record_abstract_verdict errctx ~(span : A.span) ~(callee : string) ~(predicate : string) v : bool =
  let verdict =
    match v with
    | `Proved -> Obligation.Proved
    | `Too_weak w -> Obligation.Skipped (Obligation.Abstract_too_weak w)
    | `Uninstantiated w -> Obligation.Skipped (Obligation.Abstract_uninstantiated w)
    | `Undecided -> Obligation.Skipped Obligation.Solver_undecided
  in
  Obligation.record { Obligation.span; callee; predicate; verdict; kind = Obligation.Precondition; inst = None };
  (match verdict with
   | Obligation.Skipped r when !strict_verified ->
     Err.error ~code:Err.Code.refinement_unverified errctx ~span
       (Printf.sprintf
          "`cap verified` module: cannot verify element refinement `%s` on `%s` (%s: %s)\n\
           note: pass a predicate that implies the refinement, or remove `cap verified` from this module"
          predicate callee (Obligation.reason_name r) (Obligation.reason_detail r))
   | _ -> ());
  verdict = Obligation.Proved

(* The postcondition lookup the walk hands [check_call] (design 2026-10-18
   element-flow follow-ups §3.5): a callee's proved declared return wins;
   failing that, a bare type-variable return whose every source is an element
   agreeing on one slot carries that slot ([parametric_return]'s [`Scalar]).
   The inline twin of the block walk's `let h = List.head(xs)` arm, with the
   same soundness argument and no name in between: `need_pos(List.head(xs) +
   1)`.  Solver-free, as [postcond_of] must be. *)
let postcond_param ~(cb : cbenv) (ctx : rctx) defs (ce : contenv) :
    string -> A.expr list -> (string * A.expr * string option) option =
 fun g args ->
  match postcond_of ~cb ctx defs g args with
  | Some r -> Some r
  | None ->
    (match parametric_return ~entry_of:(container_entry_of_expr ctx defs cb ce) ctx defs cb g args with
     | Some (`Scalar r) -> Some r
     | _ -> None)

(* `$tuple_proj(i, n, g(args))`: component [i] of the [n]-tuple a call
   returns, as a [launder] entry.  The `$` prefix cannot be a March
   identifier, so no program can spell it and nothing resolves it: the other
   readers of [lets] ([local_lambda_of]: lambdas only;
   [Refine_call.alias_withdrawal_cause]: a head equal to a measure spelling)
   pass it by.  The arity rides along so a reader can check it against the
   callee's declared tuple. *)
let tuple_proj (i : int) (n : int) (call : A.expr) : A.expr =
  let lit k = A.ELit (A.LitInt k, A.dummy_span) in
  A.EApp (A.EVar { A.txt = "$tuple_proj"; A.span = A.dummy_span }, [ lit i; lit n; call ], A.dummy_span)

(* A tuple or record literal built only from variables, literals and
   arithmetic on them.  Bound by `let`, its value IS the literal: nothing in it
   can run twice or differently, and [launder_shadow] retires the entry when
   any name it mentions is rebound.  So an argument naming it can be checked
   as the literal (`let q = (x, 0)` then `need(x, q)` is `need(x, (x, 0))`). *)
let rec let_value_leaf (e : A.expr) : bool =
  match e with
  | A.EVar _ | A.ELit _ -> true
  | A.EApp (A.EVar { A.txt = "+" | "-" | "*" | "negate"; _ }, xs, _) -> List.for_all let_value_leaf xs
  | A.ETuple (xs, _) -> List.for_all let_value_leaf xs
  | A.ERecord (fs, _) -> List.for_all (fun (_, x) -> let_value_leaf x) fs
  | _ -> false

let is_let_value (e : A.expr) : bool =
  match e with A.ETuple _ | A.ERecord _ -> let_value_leaf e | _ -> false

(* An argument that names a [let]-bound literal (above), read as that
   literal; any other argument unchanged. *)
let let_value_arg (lets : launder) (a : A.expr) : A.expr =
  match a with
  | A.EVar { A.txt = x; _ } -> (
    match List.assoc_opt x lets with Some rhs when is_let_value rhs -> rhs | _ -> a)
  | _ -> a

(* Push the projections a destructuring pattern binds, [lets] already
   shadowed by [names] (every binder of the construct).  Only a flat tuple of
   variables and wildcards over a direct call qualifies, and only when the
   call mentions none of the new binders (`let (xs, b) = g(xs)`: the entry
   would name the NEW `xs`). *)
let push_tuple_projs (lets : launder) ~(names : string list) (pat : A.pattern) (rhs : A.expr) : launder =
  match pat, rhs with
  | A.PatTuple (ps, _), A.EApp (A.EVar _, _, _)
    when List.for_all (function A.PatVar _ | A.PatWild _ -> true | _ -> false) ps
         && not (expr_mentions names rhs) ->
    let n = List.length ps in
    fst
      (List.fold_left
         (fun (lets, i) p ->
           match p with
           | A.PatVar x -> ((x.A.txt, tuple_proj i n rhs) :: lets, i + 1)
           | _ -> (lets, i + 1))
         (lets, 0) ps)
  | _ -> lets

(* The arity of [g]'s declared tuple return, if it declares one. *)
let tuple_arity (ctx : rctx) defs (cb : cbenv) (g : string) : int option =
  let rec strip (t : A.ty) = match unlinear t with A.TyRefine (b, _, _) -> strip b | t -> t in
  match Option.bind (callee_sig ctx defs cb g) (fun sg -> sg.ret_ty) with
  | Some t -> (match strip t with A.TyTuple ts -> Some (List.length ts) | _ -> None)
  | None -> None

(* The tuple structural induction hypothesis (leftovers design 2026-10-18
   §5.2, §5.4): a call [g(args)] to the function being walked, whose TUPLE
   element return of arity [n] is being gated (or was proved), with some
   argument a structural subvariable of its parameter — the condition
   [container_entry_of_expr]'s hypothesis arm applies to a container
   return.  Its per-component entries. *)
let tuple_self_hyp (ctx : rctx) (cb : cbenv) (g : string) (args : A.expr list) (n : int)
  : entry option list option =
  match !elem_ret_hyp with
  | Some (self, sets, Tuple h, definers, formals)
    when List.length h = n && hyp_applies ctx cb g args (self, sets, definers) ->
    (* A relational component is read at this self-call's actuals (phase 4,
       §2.3); one that does not move carries nothing. *)
    Some
      (List.map
         (function
           | Some e when entry_is_closed e -> Some e
           | Some e -> lend_entry ~formals ~args e
           | None -> None)
         h)
  | _ -> None

(* ── Element subtyping: does [have]'s every entry meet [want]? (multi-arg
   design 2026-10-18 §2.4) ─────────────────────────────────────────────────
   The one implication routine between two entries of the same container,
   [subject] the value [have] describes (a variable's name, `f(…)`).

   Without relations on either side it is the pre-relation arm of
   [check_elements], unchanged (same queries, same ledger triples): slot by
   slot, a refined want slot against a refined have slot is the implication on
   a fresh `$elem` (one [check_call], one ledger entry); a want slot the have
   side promises nothing about is a recorded skip; a nested container slot is
   a recorded skip too (no scalar stand-in for a symbolic nested element).

   With a relation on either side (phase 1b), PROJECTION and relational
   subtyping: one fresh constant `$elem_j` per slot [j] the have side says
   something about (a deterministic name, no counter), carrying have slot
   [j]'s fact (or `true` at its sort when only a relation mentions it); every
   have relation, at those constants, is a path fact.  Each refined want slot
   [i] is then the goal "want slot [i] at `$elem_i`", and each want relation
   the goal "the relation at its slots' constants" (a one-parameter signature
   over its last slot, the others in scope): one [check_call], one ledger
   entry each.  Validity quantifies the constants universally, and
   `(∃k. A) ⇒ D ≡ ∀k. (A ⇒ D)` for `k` not free in [D], so this is the
   sound and complete projection of an entry onto the demanded slots.  A want
   slot or relation over a slot the have side says nothing about is the
   recorded skip, never a silent drop; a slot whose sort no marker gives
   declines (a recorded skip, never an Int default: AR phase 2's q09b). *)
let entry_implies (cx : call_ctx) errctx ~(span : A.span) ~(callee : string) ~(subject : string)
    ~(have : entry) ~(want : entry) : bool =
  let xsp = span and x = subject in
  let slots = want.slots and src_slots = have.slots in
  let n = max (List.length slots) (List.length src_slots) in
  if have.rels = [] && want.rels = [] then
    List.fold_left
      (fun acc i ->
        let want = Option.join (List.nth_opt slots i) in
        let have = Option.join (List.nth_opt src_slots i) in
        let ok =
          match want, have with
          | None, _ -> true
          | Some (Refined r), Some (Refined q) ->
            let sg = elem_sig ~name:"$elem" r in
            let rp = List.hd sg.refined in
            let sc = ("$elem", q) :: scope_shadow cx.sc [ "$elem" ] in
            let cx = { cx with sc } in
            let out = ref None in
            check_call cx ~span:xsp ~callee:x ~subject:Element_domain ~goal_scope_facts:true ~verdict_out:out sg
              [ A.EVar { A.txt = "$elem"; A.span = xsp } ] rp;
            !out = Some Obligation.Proved
          | Some (Refined (_, p, _)), _ ->
            record_elem_skip errctx ~span:xsp ~callee ~predicate:(pred_str p)
              ~what:(Printf.sprintf "the elements of `%s` are not known to satisfy it (its declared element type is not refined there)" x);
            false
          | Some (Container inner), _ ->
            record_elem_skip errctx ~span:xsp ~callee ~predicate:(first_slot_pred inner.slots)
              ~what:(Printf.sprintf "`%s`'s nested elements cannot be compared symbolically; build the nested container from literals or destructure it" x);
            false
        in
        acc && ok)
      true (List.init n Fun.id)
  else begin
    let hslot j = Option.join (List.nth_opt src_slots j) in
    let in_rel j (r : rel) = List.exists (fun (j', _, _) -> j' = j) r.rel_args in
    let informed j =
      (match hslot j with Some (Refined _) -> true | _ -> false) || List.exists (in_rel j) have.rels
    in
    (* The constant's sort marker: the have slot's, else the slot's in a have
       relation, a want relation or the want slot (I3: each is the slot's
       declared base).  [None]: unknown. *)
    let marker j : string option option =
      let of_rels rs =
        List.find_map (fun (r : rel) -> List.find_map (fun (j', _, m) -> if j' = j then Some m else None) r.rel_args) rs
      in
      match hslot j with
      | Some (Refined (_, _, m)) -> Some m
      | _ ->
        (match of_rels have.rels with
         | Some m -> Some m
         | None ->
           (match of_rels want.rels with
            | Some m -> Some m
            | None ->
              (match Option.join (List.nth_opt slots j) with Some (Refined (_, _, m)) -> Some m | _ -> None)))
    in
    (* `$elem_<j>`, suffixed with a binder the declarations spell for slot
       [j] (want first) so a counterexample reads `x = -1, y = 0`
       ([render_model_entry]); `$`-prefixed, so no program name is captured,
       and a pure function of the two entries (determinism). *)
    let cname j =
      let named = function Some b when b <> "_" -> Some b | _ -> None in
      let of_rels rs =
        List.find_map
          (fun (r : rel) -> List.find_map (fun (j', b, _) -> if j' = j then named (Some b) else None) r.rel_args)
          rs
      in
      let of_slot ss = match Option.join (List.nth_opt ss j) with Some (Refined (b, _, _)) -> named (Some b) | _ -> None in
      let label =
        match of_rels want.rels with
        | Some b -> Some b
        | None ->
          (match of_slot slots with
           | Some b -> Some b
           | None -> (match of_slot src_slots with Some b -> Some b | None -> of_rels have.rels))
      in
      "$elem_" ^ string_of_int j ^ match label with Some b -> "_" ^ b | None -> ""
    in
    let cvar j = A.EVar { A.txt = cname j; A.span = xsp } in
    let known = List.filter informed (List.init n Fun.id) in
    match List.find_opt (fun j -> marker j = None) known with
    | Some j ->
      record_elem_skip errctx ~span:xsp ~callee ~predicate:(first_slot_pred slots)
        ~what:(Printf.sprintf "the element type of slot %d of `%s` is not known here" j x);
      false
    | None ->
      let facts =
        List.map
          (fun j ->
            match hslot j with
            | Some (Refined q) -> (cname j, q)
            | _ -> (cname j, ("_", A.ELit (A.LitBool true, xsp), Option.get (marker j))))
          known
      in
      let at_consts (r : rel) =
        subst_params (List.map (fun (j, b, _) -> (b, cvar j)) r.rel_args) r.rel_pred
      in
      let sc = facts @ scope_shadow cx.sc (List.map fst facts) in
      let path = List.map (fun r -> (at_consts r, false)) have.rels @ path_shadow cx.path (List.map fst facts) in
      let cx = { cx with sc; path } in
      let goal ~(j : int) (r : string * A.expr * string option) : bool =
        let sg = elem_sig ~name:(cname j) r in
        let rp = List.hd sg.refined in
        let out = ref None in
        check_call cx ~span:xsp ~callee:x ~subject:Element_domain ~goal_scope_facts:true ~verdict_out:out sg
          [ cvar j ] rp;
        !out = Some Obligation.Proved
      in
      let slot_oks =
        List.map
          (fun i ->
            match Option.join (List.nth_opt slots i) with
            | None -> true
            | Some (Refined ((_, p, _) as r)) ->
              if informed i then goal ~j:i r
              else begin
                record_elem_skip errctx ~span:xsp ~callee ~predicate:(pred_str p)
                  ~what:(Printf.sprintf "the elements of `%s` are not known to satisfy it (its declared element type is not refined there)" x);
                false
              end
            | Some (Container inner) ->
              record_elem_skip errctx ~span:xsp ~callee ~predicate:(first_slot_pred inner.slots)
                ~what:(Printf.sprintf "`%s`'s nested elements cannot be compared symbolically; build the nested container from literals or destructure it" x);
              false)
          (List.init (List.length slots) Fun.id)
      in
      let rel_oks =
        List.map
          (fun (r : rel) ->
            match List.find_opt (fun (j, _, _) -> not (informed j)) r.rel_args with
            | Some _ ->
              record_elem_skip errctx ~span:xsp ~callee ~predicate:(pred_str r.rel_pred)
                ~what:(Printf.sprintf "the entries of `%s` are not known to satisfy this relation (its declared element type says nothing about one of the related slots)" x);
              false
            | None ->
              (* The relation's own signature, one parameter per related
                 slot (the `_`-spelled one last, as the refined parameter's
                 binder), at the slots' constants: the ledger shows the
                 relation as written. *)
              let named =
                let blank, rest = List.partition (fun (_, b, _) -> b = "_") r.rel_args in
                rest @ blank
              in
              (match List.rev named with
               | (_, lb, lm) :: _ ->
                 let sg =
                   { param_names = List.map (fun (_, b, _) -> b) named
                   ; param_str = List.map (fun (_, _, m) -> m = Some str_sort) named
                   ; param_scalar = List.map (fun (_, _, m) -> scalar_sort_or_int m) named
                   ; param_tys = List.map (fun _ -> None) named
                   ; refined = [ { idx = List.length named - 1; binder = lb; pred = r.rel_pred; sort = lm } ]
                   ; ret = None
                   ; ret_sort = None
                   ; ret_ty = None }
                 in
                 let out = ref None in
                 check_call cx ~span:xsp ~callee:x ~subject:Element_domain ~goal_scope_facts:true ~verdict_out:out
                   sg (List.map (fun (j, _, _) -> cvar j) named) (List.hd sg.refined);
                 !out = Some Obligation.Proved
               | [] ->
                 (* A relation over no slot cannot be checked here: never
                    owed-and-forgotten (review C1; no constructor builds one). *)
                 record_elem_skip errctx ~span:xsp ~callee ~predicate:(pred_str r.rel_pred)
                   ~what:"the relation names no element slot";
                 false))
          want.rels
      in
      List.for_all Fun.id (slot_oks @ rel_oks)
  end

(* ── Arity-n abstract refinements at a call (multi-arg design 2026-10-18 §4,
   phase 2) ───────────────────────────────────────────────────────────────
   A callee whose return relates sibling slots through an abstract refinement
   of several arguments, `filt(a, keep : ({x : k | true}) -> ({y : v | true})
   -> {Bool | _ == p(x, y)}) : Assoc({x : k | true}, {y : v | p(x, y)})`.
   The arity-1 path ([abstract_flow], [abstract_param_entry]) is not touched:
   everything here applies only when the callee's abstract refinement has
   arity ≥ 2 ([Refine_abstract.arity_of]), so an arity-1 call sends exactly
   the queries it did. *)

(* The callee's abstract refinements of arity ≥ 2. *)
let nary_abstracts (fd : A.fn_def) (abs : string list) : string list =
  List.filter
    (fun p -> match Refine_abstract.arity_of ~is_known:known_predicate_fn fd p with Some n -> n >= 2 | None -> false)
    abs

(* [t] read as an entry with [abs] uninterpreted, i.e. as inside the
   declaring definition ([abstract_tyvar_slot], [abstract_rel_binders]):
   the callee's declared entry, keeping its applications of [abs] (§4.2 step
   1).  Syntactic: nothing about the caller is consulted. *)
let abstract_entry_of_ty ~(abs : string list) (t : A.ty) : entry option =
  let saved = !current_abstracts in
  current_abstracts := abs;
  Fun.protect ~finally:(fun () -> current_abstracts := saved) (fun () -> elem_refinement (Some t))

(* Per slot of the declared container application at the top of [t]:
   whether its base is a type variable (its sort is then the caller's). *)
let slot_is_tyvar (t : A.ty) : bool list =
  let rec strip (t : A.ty) = match unlinear t with A.TyRefine (b, _, _) -> strip b | t -> t in
  match strip t with
  | A.TyCon (_, args) -> List.map (fun a -> match strip a with A.TyVar _ -> true | _ -> false) args
  | _ -> []

(* The element sort markers of an expression of container type, per type
   argument, from the typechecker's span table ([None]: not known; [Some
   None]: Int).  The arity-n twin of [elem_marker_of_arg] (§2.3,
   `elem_markers_of_arg`). *)
let elem_markers_of_expr (a : A.expr) : string option option list =
  match !call_type_map with
  | None -> []
  | Some tm ->
    let module T = March_typecheck.Typecheck in
    let rec strip t = match T.repr t with T.TLin (_, b) -> strip b | t -> t in
    (match Option.map strip (Hashtbl.find_opt tm (T.span_of_expr a)) with
     | Some (T.TCon (_, es)) ->
       List.map
         (fun e ->
           match sort_of_tc_ty e with
           | Some Smt.SInt -> Some None
           | Some Smt.SBool -> Some (Some bool_sort)
           | Some Smt.SFloat -> Some (Some float_sort)
           | Some (Smt.SData (n, _)) -> Some (Some n)
           | _ -> None)
         es
     | _ -> [])

(* What the actual at an arity-[n] [p]'s definer position instantiates it to
   (§4.1), as [(params, q)], or why not:
   - an uncurried lambda of [n] parameters (`fn (k, v) -> …`), for a callee
     that calls the callback `keep(k, v)`;
   - a curried chain of one-parameter lambdas (`fn k -> fn v -> …`), whose
     intermediate lambdas have no body but the next lambda;
   - a `let`-bound lambda of either form ([local_lambda]);
   - a name [named] resolves with a proved `{Bool | _ == e}` return over
     [n] parameters: a named function, or a callback parameter whose chain
     type carries that codomain ([chain_sig_of_ty]).
   The body is read by [inline_bool_body] over the parameter list, and must
   mention nothing but those parameters (the capture decline); a call it
   relies on whose precondition would need discharging over several
   parameters declines too (no scratch discharge over several fresh
   values). *)
let cap_prefix = "$cap$"

(* The placeholder a captured caller name [c] travels as, between the
   abstract's application and the substitution of the callee's formals. *)
let cap_name (c : string) : string = cap_prefix ^ c

let cap_of (v : string) : string option =
  let k = String.length cap_prefix in
  if String.length v > k && String.sub v 0 k = cap_prefix then Some (String.sub v k (String.length v - k))
  else None

(* The captured caller names still in [e] (as their placeholders). *)
let entry_caps (e : entry) : string list =
  let acc = ref [] in
  let rec go (x : A.expr) =
    match x with
    | A.EVar { A.txt; _ } ->
      (match cap_of txt with Some c when not (List.mem c !acc) -> acc := c :: !acc | _ -> ())
    | A.EApp (f, args, _) -> go f; List.iter go args
    | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) -> List.iter go es
    | A.EField (r, _, _) | A.EAnnot (r, _, _) -> go r
    | _ -> ()
  in
  let rec ent (e : entry) =
    List.iter
      (function Some (Refined (_, q, _)) -> go q | Some (Container inner) -> ent inner | None -> ())
      e.slots;
    List.iter (fun (r : rel) -> go r.rel_pred) e.rels
  in
  ent e;
  List.rev !acc

(* [instantiate_entry] for an entry instantiated from a reading that
   CAPTURES caller names (each as [cap_name c]): every placeholder is one
   more formal whose actual is the caller's own variable [c], so the callee's
   formals and the captures are substituted together, simultaneously, and
   [instantiate_entry]'s binder renaming (a slot binder to `_`, a relation's
   binders to `$s<j>` when an actual mentions them) keeps a caller `y` apart
   from a slot binder `y`.  A caller name equal to a formal (`n`) is
   therefore never read as the formal: the formal's occurrences came from the
   declaration, the capture's from the lambda (review C4).  The formals and
   actuals must line up one to one (a defaulted or missing actual would shift
   the appended positions), else a capture declines. *)
let instantiate_entry_caps ~(mode : [ `Stable | `Any ]) ~(formals : string list) ~(args : A.expr list)
    (e : entry) : (entry, string) result =
  match entry_caps e with
  | [] -> instantiate_entry ~mode ~formals ~args e
  | caps when List.length formals <> List.length args ->
    Error
      (Printf.sprintf "it captures `%s`, and the call's arguments do not line up with the parameters"
         (List.hd caps))
  | caps ->
    let formals = formals @ List.map cap_name caps in
    let args = args @ List.map (fun c -> A.EVar { A.txt = c; A.span = A.dummy_span }) caps in
    Result.bind (instantiate_entry ~mode ~formals ~args e) (fun e' ->
        match entry_caps e' with
        | [] -> Ok e'
        | c :: _ -> Error (Printf.sprintf "its capture of `%s` cannot be read at this call" c))

let instantiate_abstract_n ?(stable : string -> bool = fun _ -> false)
    ~(named : string -> (string list * A.expr * A.expr list) option)
    ~(local_lambda : string -> A.expr option) (fd : A.fn_def) (p : string) (n : int)
    (args : A.expr list) : (string list * A.expr, string) result =
  (* [lam]: the lambda as written, for R2's free-in-the-lambda test; [None]
     for a callable passed by name (no capture). *)
  let read ?lam ys body =
    match duplicate_binder ys with
    | Some x -> Error (Printf.sprintf "the lambda passed for `%s` binds `%s` twice" p x)
    | None ->
    match inline_bool_body ~named ~local_lambda ~binders:ys body with
    | Error w -> Error (Printf.sprintf "the lambda passed for `%s` %s" p w)
    | Ok (r, obs) ->
      (* R2's rule at arity n: a name of the reading other than the
         parameters is a CAPTURE when it is written free in the lambda and
         [stable] (an enclosing immutable binder).  It is renamed to its
         placeholder, which no formal, binder or March variable can spell,
         and [instantiate_entry_caps] substitutes it back. *)
      let caps = List.filter (fun c -> not (List.mem c ys)) (pred_value_names "$no_binder" r) in
      let captured c =
        match lam with Some l -> stable c && Refine_scope.expr_mentions_free c l | None -> false
      in
      match List.find_opt (fun c -> not (captured c)) caps with
      | Some c when (match lam with Some l -> Refine_scope.expr_mentions_free c l | None -> false) ->
        Error
          (Printf.sprintf "the lambda passed for `%s` captures `%s`, which is not a local binding of this call" p c)
      | Some _ -> Error (Printf.sprintf "the lambda passed for `%s` mentions a name other than its own parameters" p)
      | None ->
      let r = subst_params (List.map (fun c -> (c, A.EVar { A.txt = cap_name c; A.span = A.dummy_span })) caps) r in
      if classify_pred "$no_binder" (ys @ List.map cap_name caps) r = Unusable then
        Error (Printf.sprintf "the lambda passed for `%s` mentions a name other than its own parameters" p)
      else
        (match obs with
         | [] -> Ok (ys, r)
         | o :: _ ->
           Error
             (Printf.sprintf
                "the lambda passed for `%s` calls `%s`, whose precondition `%s` is not discharged for a \
                 callback of %d arguments"
                p o.ob_callee (reading_str o.ob_pre) n))
  in
  let wrong () =
    Error
      (Printf.sprintf
         "the lambda passed for `%s` does not take %d parameters (`fn (a, b) -> …` or `fn a -> fn b -> …`)" p n)
  in
  let of_lambda (lam : A.expr) =
    match lam with
    | A.ELam (ps, body, _) when List.length ps = n ->
      read ~lam (List.map (fun (prm : A.param) -> prm.A.param_name.A.txt) ps) body
    | A.ELam ([ _ ], _, _) ->
      (* A curried chain: peel one-parameter lambdas whose body is exactly
         the next lambda. *)
      let rec peel acc k (e : A.expr) =
        match e with
        | A.EBlock ([ e' ], _) when k > 0 -> peel acc k e'
        | A.ELam ([ prm ], body, _) when k > 0 -> peel (prm.A.param_name.A.txt :: acc) (k - 1) body
        | body when k = 0 -> Some (List.rev acc, body)
        | _ -> None
      in
      (match peel [] n lam with Some (ys, body) -> read ~lam ys body | None -> wrong ())
    | A.ELam _ -> wrong ()
    | _ -> Error (Printf.sprintf "the argument passed for `%s` is not a lambda" p)
  in
  let by_name g =
    match named g with
    | Some (xs, e, []) when List.length xs = n -> Ok (xs, e)
    | Some (xs, _, pre :: _) when List.length xs = n ->
      Error
        (Printf.sprintf "`%s`, passed for `%s`, has a precondition `%s` that is not discharged here" g p
           (reading_str pre))
    | _ ->
      Error
        (Printf.sprintf
           "`%s`, passed for `%s`, has no proved `{Bool | _ == …}` return over %d parameters" g p n)
  in
  match
    Option.bind (Refine_abstract.definer_index ~is_known:known_predicate_fn fd p) (List.nth_opt args)
  with
  | Some (A.ELam _ as lam) -> of_lambda lam
  | Some (A.EVar { A.txt = g; _ }) ->
    (match local_lambda g with
     | Some lam when Refine_scope.expr_mentions_free g lam ->
       Error (Printf.sprintf "`%s`, passed for `%s`, is a `let`-bound lambda that names itself" g p)
     | Some lam -> of_lambda lam
     | None -> by_name g)
  | Some _ ->
    Error
      (Printf.sprintf
         "the argument passed for `%s` is neither a lambda nor a name with a proved predicate contract" p)
  | None -> Error (Printf.sprintf "no argument at the position that defines `%s`" p)

(* The callable as the user wrote it, for a too-weak detail. *)
let nary_source_str (fd : A.fn_def) (p : string) (args : A.expr list) (ys, q) : string =
  match Option.bind (Refine_abstract.definer_index ~is_known:known_predicate_fn fd p) (List.nth_opt args) with
  | Some (A.EVar { A.txt = g; _ }) -> Printf.sprintf "`%s` (`%s`)" g (pred_str q)
  | Some (A.ELam (ps, src, _)) when List.length ps >= 2 ->
    Printf.sprintf "`fn (%s) -> %s`"
      (String.concat ", " (List.map (fun (prm : A.param) -> prm.A.param_name.A.txt) ps))
      (lambda_src_str src)
  | Some (A.ELam _ as lam) ->
    let rec go (e : A.expr) =
      match e with
      | A.ELam ([ prm ], body, _) -> "fn " ^ prm.A.param_name.A.txt ^ " -> " ^ go body
      | A.EBlock ([ e ], _) -> go e
      | e -> lambda_src_str e
    in
    "`" ^ go lam ^ "`"
  | _ -> Printf.sprintf "`fn (%s) -> %s`" (String.concat ", " ys) (pred_str q)

(* [e] with every abstract [p] of [insts] instantiated (β-substituted) and
   each relation's arguments cut down to the slots its predicate still
   names, then normalised (I1: a relation over one slot becomes that slot's
   fact, §3b).  [markers j]: slot [j]'s sort marker when its base is a type
   variable (from the caller); [Error j] when it is needed and unknown. *)
let own_prefix = "$own$"

(* Rename the applications of the CALLER's abstract refinements
   ([current_abstracts]) in [e]: [to_own] to a placeholder, [of_own] back.
   A definer passed through (`Map.filter(m, keep, cmp)` inside `fn mfilt(…,
   keep : k -> v -> Bool[p], …)`) reads as the caller's own `p(k, v)`; when
   the callee's abstract is spelled `p` as well, the callee's substitution
   and the "not instantiated" guard ([entry_mentions]) cannot tell the two
   apart.  A placeholder no March name can spell keeps them apart until the
   callee's are gone. *)
let rec rename_heads (f : string -> string option) (e : A.expr) : A.expr =
  let go = rename_heads f in
  match e with
  | A.EApp (A.EVar ({ A.txt; _ } as n), args, sp) ->
    let n = match f txt with Some t -> { n with A.txt = t } | None -> n in
    A.EApp (A.EVar n, List.map go args, sp)
  | A.EApp (g, args, sp) -> A.EApp (go g, List.map go args, sp)
  | A.ETuple (es, sp) -> A.ETuple (List.map go es, sp)
  | A.ECon (c, es, sp) -> A.ECon (c, List.map go es, sp)
  | A.EAtom (a, es, sp) -> A.EAtom (a, List.map go es, sp)
  | A.EAnnot (x, t, sp) -> A.EAnnot (go x, t, sp)
  | A.EField (r, n, sp) -> A.EField (go r, n, sp)
  (* A bounded quantifier's body is a lambda; its binder is a variable, never
     an applied head, so renaming heads under it cannot capture. *)
  | A.ELam (ps, b, sp) -> A.ELam (ps, go b, sp)
  | e -> e

let to_own (e : A.expr) : A.expr =
  let own = !current_abstracts in
  if own = [] then e else rename_heads (fun t -> if List.mem t own then Some (own_prefix ^ t) else None) e

let of_own_entry (e : entry) : entry =
  let k = String.length own_prefix in
  let back =
    rename_heads (fun t ->
        if String.length t > k && String.sub t 0 k = own_prefix then Some (String.sub t k (String.length t - k))
        else None)
  in
  let rec ent (e : entry) =
    { e with
      slots =
        List.map
          (function
            | Some (Refined (b, q, m)) -> Some (Refined (b, back q, m))
            | Some (Container inner) -> Some (Container (ent inner))
            | None -> None)
          e.slots
    ; rels = List.map (fun (r : rel) -> { r with rel_pred = back r.rel_pred }) e.rels }
  in
  ent e

(* The result keeps the caller's own abstract applications as placeholders
   ([to_own]); the caller checks [entry_mentions] on it and then gives them
   back with [of_own_entry]. *)
let instantiate_nary_entry ~(insts : (string * (string list * A.expr)) list)
    ~(tyvar : int -> bool) ~(marker : int -> string option option) (e : entry) : (entry, int) result =
  let insts = List.map (fun (p, (ys, q)) -> (p, (ys, to_own q))) insts in
  let inst (q : A.expr) =
    List.fold_left
      (fun q (p, yq) -> Refine_abstract.subst_abstract_n ~subst:subst_params p yq q)
      q insts
  in
  let bad = ref None in
  let mk j (m : string option) =
    if tyvar j then (match marker j with Some m' -> m' | None -> (if !bad = None then bad := Some j); m) else m
  in
  let slots =
    List.mapi
      (fun j s ->
        match s with
        | Some (Refined (b, q, m)) ->
          let q = inst q in
          (match q with
           | A.ELit (A.LitBool true, _) -> None
           | _ -> Some (Refined (b, q, mk j m)))
        | s -> s)
      e.slots
  in
  (* A relation that is exactly `p($s0, $s1)` over synthetic binders (the
     sugar's expansion, [Refine_abstract.expand_markers]) takes the binders
     of the callable it is instantiated from, so a diagnostic reads `k > v`,
     never `$s0 > $s1` (review minor).  The reading [q] is over [ys] alone
     ([instantiate_abstract_n]'s capture decline), so the renamed relation is
     [q] itself and nothing can be captured. *)
  let source_binders (r : rel) : rel option =
    let synthetic b = String.length b > 0 && b.[0] = '$' in
    let plain y = y <> "_" && not (synthetic y) in
    match r.rel_pred with
    | A.EApp (A.EVar { A.txt = p; _ }, args, _) ->
      (match List.assoc_opt p insts with
       | Some (ys, q)
         when List.length ys = List.length args
              && List.for_all plain ys
              && duplicate_binder ys = None
              && List.for_all (fun (_, b, _) -> synthetic b) r.rel_args ->
         let arg_names = List.map (function A.EVar { A.txt; _ } -> Some txt | _ -> None) args in
         if List.exists Option.is_none arg_names then None
         else
           let ren = List.combine (List.map Option.get arg_names) ys in
           if
             List.length (List.sort_uniq compare (List.map fst ren)) <> List.length ren
             || List.exists (fun (_, b, _) -> not (List.mem_assoc b ren)) r.rel_args
           then None
           else
             Some
               { rel_args = List.map (fun (j, b, m) -> (j, List.assoc b ren, m)) r.rel_args
               ; rel_pred = q }
       | _ -> None)
    | _ -> None
  in
  let rels =
    List.map
      (fun (r : rel) ->
        let r, pred =
          match source_binders r with Some r' -> (r', r'.rel_pred) | None -> (r, inst r.rel_pred)
        in
        let named =
          List.filter_map
            (fun (j, b, m) -> if expr_mentions [ b ] pred then Some (j, b, mk j m) else None)
            r.rel_args
        in
        (* A predicate that names NO slot any more (`fn (_k, _v) -> false`)
           still holds of every entry: it keeps its original slots, never
           an empty list, which [normalize_entry] would drop.  On the want
           side the call then owes it; on the have side it is the (sound)
           fact it is (review C1). *)
        let rel_args = if named = [] then List.map (fun (j, b, m) -> (j, b, mk j m)) r.rel_args else named in
        { rel_args; rel_pred = pred })
      e.rels
  in
  match !bad with
  | Some j -> Error j
  | None -> Ok (normalize_entry { e with slots; rels })

(* §4.2: a call [g(args)] whose declared return relates sibling slots
   through an arity-n abstract refinement, against [want].  [None]: not such
   a callee (the caller falls through to [abstract_flow] / [demand_flow]).
   One verdict per demanded call (decision 4): the produced entry is
   checked against [want] by [entry_implies] in a scratch ledger. *)
let abstract_flow_n ?component ?(call : A.expr option) ~root defs (ctx : rctx) path lets sc re (cb : cbenv)
    (ce : contenv) ~(span : A.span) ~(callee : string) (want : entry) (g : string) (args : A.expr list)
  : [ `Proved | `Too_weak of string | `Uninstantiated of string | `Undecided ] option =
  let abs = callee_abstracts ctx g in
  match component, abs, resolve_key ctx g with
  | None, _ :: _, Some key ->
    (match Hashtbl.find_opt fn_defs_tbl key with
     | Some (_, fd) ->
       let nary = nary_abstracts fd abs in
       (match nary, fd.A.fn_ret_ty with
        | _ :: _, Some rt ->
          (match abstract_entry_of_ty ~abs rt with
           | Some ent when ent.cont = want.cont && entry_mentions nary ent ->
             let uninst w = Some (`Uninstantiated w) in
             let unary = List.filter (fun p -> not (List.mem p nary)) abs in
             if entry_mentions unary ent then
               uninst
                 (Printf.sprintf "`%s`'s element return applies abstract refinements of different arities" g)
             else if not (Hashtbl.mem elem_ret_proved key || Hashtbl.mem elem_ret_assumed key) then
               uninst
                 (Printf.sprintf "`%s`'s own body is not proved to return elements satisfying `%s`" g
                    (String.concat "`, `" nary))
             else
               (* §4.2 step 2 / §7.2: an ASSUMED element return gates on P1
                  only, and is never conjoined with an input's entry. *)
               let assumed = not (Hashtbl.mem elem_ret_proved key) in
               let is_known = known_predicate_fn in
               let tyvars = slot_is_tyvar rt in
               let tyvar j = Option.value ~default:false (List.nth_opt tyvars j) in
               let is_tv b = String.length b > 0 && (match b.[0] with 'a' .. 'z' -> true | _ -> false) in
               let bases =
                 List.sort_uniq compare
                   (List.concat_map
                      (fun p -> Option.value ~default:[] (Refine_abstract.positive_bases ~is_known fd p))
                      nary)
                 |> List.filter is_tv
               in
               if bases <> [] && not ((if assumed then p1_ok else parametric_ok) ctx g bases) then
                 uninst
                   (Printf.sprintf "`%s` is not known to be parametric in %s" g
                      (String.concat ", " (List.map (fun b -> "`" ^ b ^ "`") bases)))
               else
                 let named = named_predicate_n (callee_sig ctx defs cb) in
                 let rec inst_all acc = function
                   | [] -> Ok (List.rev acc)
                   | p :: rest ->
                     let n = Option.value ~default:2 (Refine_abstract.arity_of ~is_known fd p) in
                     (match
                        instantiate_abstract_n ~stable:(stable_local ctx) ~named ~local_lambda:(local_lambda_of lets)
                          fd p n args
                      with
                      | Ok yq -> inst_all ((p, yq) :: acc) rest
                      | Error w -> Error w)
                 in
                 (match inst_all [] nary with
                  | Error w -> uninst w
                  | Ok insts ->
                    (* The sort of a type-variable slot is the caller's: the
                       demand's, else the call's own type ([elem_markers_of_expr]). *)
                    let want_marker j =
                      match Option.join (List.nth_opt want.slots j) with
                      | Some (Refined (_, _, m)) -> Some m
                      | _ ->
                        List.find_map
                          (fun (r : rel) -> List.find_map (fun (j', _, m) -> if j' = j then Some m else None) r.rel_args)
                          want.rels
                    in
                    let call_markers = match call with Some c -> elem_markers_of_expr c | None -> [] in
                    let marker j =
                      match want_marker j with
                      | Some m -> Some m
                      | None -> Option.join (List.nth_opt call_markers j)
                    in
                    (match instantiate_nary_entry ~insts ~tyvar ~marker ent with
                     | Error j ->
                       uninst
                         (Printf.sprintf "the element type of slot %d of `%s`'s result is not known here" j g)
                     | Ok produced when entry_mentions nary produced ->
                       (* An application [subst_abstract_n] did not reach (under
                          an `if`, a `match`): it would be read in the caller's
                          namespace (review I3; arity 1 declines the same shape
                          in [abstract_slot_of_ty]). *)
                       uninst
                         (Printf.sprintf "`%s`'s element return applies `%s` where it is not instantiated" g
                            (String.concat "`, `" nary))
                     | Ok produced ->
                       let produced = of_own_entry produced in
                       (* Review C4: the declared entry is in the CALLEE's
                          namespace (`{y | p(x, y) && y > n}` names its [n]),
                          moved to this call's actuals exactly as a relational
                          element return is ([lend_entry]'s [`Stable] rule); one
                          that cannot move declines.  Arity 1 requires the slot
                          closed over its binder ([abstract_slot_of_ty]). *)
                       match instantiate_entry_caps ~mode:`Stable ~formals:(sig_of_fn fd).param_names ~args produced with
                       | Error why ->
                         uninst (Printf.sprintf "`%s`'s element return cannot be read at this call: %s" g why)
                       | Ok produced ->
                       (* §4.2 step 4, the conjunction with the argument's own
                          entry: only through one argument that is the single
                          source of every type-variable slot, slot for slot.
                          Its SLOT facts only: a relation of the input's entries
                          is not one of the result's (phase 1b ruling: a
                          parametric callee may pair fields of different
                          entries; the produced relation is sound only because
                          the callee's body was checked against `$abs_p` for
                          every entry it built). *)
                       let src_arg =
                         match callee_sig ctx defs cb g with
                         | Some _ when assumed -> None
                         | Some sg ->
                           let srcs =
                             List.filter_map
                               (fun (j, tv) ->
                                 if not tv then None
                                 else
                                   let b =
                                     let rec strip (t : A.ty) =
                                       match unlinear t with A.TyRefine (b, _, _) -> strip b | t -> t
                                     in
                                     match strip rt with
                                     | A.TyCon (_, targs) ->
                                       (match Option.map strip (List.nth_opt targs j) with
                                        | Some (A.TyVar { A.txt; _ }) -> Some txt
                                        | _ -> None)
                                     | _ -> None
                                   in
                                   Some (j, Option.bind b (sources_of sg)))
                               (List.mapi (fun j tv -> (j, tv)) tyvars)
                           in
                           (match srcs with
                            | [] -> None
                            | (_, Some [ Src_elem (i, [ _ ]) ]) :: _ ->
                              if
                                List.for_all
                                  (fun (j, s) ->
                                    match s with
                                    | Some [ Src_elem (i', [ (c, j') ]) ] -> i' = i && j' = j && c = produced.cont
                                    | _ -> false)
                                  srcs
                              then Some i
                              else None
                            | _ -> None)
                         | None -> None
                       in
                       let arg_entry =
                         match src_arg with
                         | Some i -> Option.bind (List.nth_opt args i) (container_entry_of_expr ctx defs cb ce)
                         | None -> None
                       in
                       (* Only the slots whose type variable passed the
                          parametric gate carry the input's fact (review minor:
                          the gate above is on [p]'s positive bases, and a
                          slot outside them, `w` in `Tri(k[p], v[p], w)`, was
                          never checked). *)
                       let gated_slot j =
                         let rec strip (t : A.ty) = match unlinear t with A.TyRefine (b, _, _) -> strip b | t -> t in
                         match strip rt with
                         | A.TyCon (_, targs) ->
                           (match Option.map strip (List.nth_opt targs j) with
                            | Some (A.TyVar { A.txt; _ }) -> List.mem txt bases || parametric_ok ctx g [ txt ]
                            | _ -> false)
                         | _ -> false
                       in
                       let produced =
                         match arg_entry with
                         | Some ae when ae.cont = produced.cont ->
                           let slots = List.mapi (fun j s -> if gated_slot j then s else None) ae.slots in
                           entry_meet { ae with slots; rels = [] } produced
                         | _ -> produced
                       in
                       let declined_input =
                         match src_arg, arg_entry with
                         | None, _ ->
                           (* The conjunction is declined: name an input whose
                              own facts are therefore not carried. *)
                           List.find_map
                             (fun (a : A.expr) ->
                               match a, container_entry_of_expr ctx defs cb ce a with
                               | A.EVar { A.txt; _ }, Some e when e.cont = produced.cont -> Some txt
                               | _ -> None)
                             args
                         | _ -> None
                       in
                       let cx =
                         { root; errctx = Err.create (); postcond = postcond_of ~cb ctx defs; path; lets; sc; re
                         ; binds = ctx.binds; demand = None }
                       in
                       let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
                       let ok, recorded =
                         Fun.protect
                           ~finally:(fun () ->
                             strict_verified := saved_strict;
                             unverified_hinted := saved_hinted)
                           (fun () ->
                             Obligation.with_scratch (fun () ->
                                 strict_verified := false;
                                 let before = List.length (Obligation.all ()) in
                                 let ok =
                                   entry_implies cx (Err.create ()) ~span ~callee ~subject:(g ^ "(…)") ~have:produced
                                     ~want
                                 in
                                 let all = Obligation.all () in
                                 (ok, List.filteri (fun i _ -> i >= before) all)))
                       in
                       let violated =
                         List.find_opt
                           (fun (o : Obligation.t) -> o.Obligation.verdict = Obligation.Violated)
                           recorded
                       in
                       if ok && recorded <> []
                          && List.for_all (fun (o : Obligation.t) -> o.Obligation.verdict = Obligation.Proved) recorded
                       then Some `Proved
                       else
                         (match violated with
                          | Some o ->
                            let source =
                              String.concat ", "
                                (List.map (fun (p, yq) -> nary_source_str fd p args yq) insts)
                            in
                            let note =
                              match declined_input with
                              | Some x -> Printf.sprintf "; `%s`'s own element facts are not carried through `%s`" x g
                              | None -> ""
                            in
                            Some
                              (`Too_weak
                                (Printf.sprintf "%s does not imply `%s`%s" source o.Obligation.predicate note))
                          | None -> Some `Undecided)))
           | _ -> None)
        | _ -> None)
     | None -> None)
  | _ -> None

(* §4.3: a parameter whose type relates sibling slots through one of the
   callee's arity-n abstract refinements (`need(a : Assoc({x : k | true}, {y
   : v | p(x, y)}), keep : …)`) obliges the caller's container to satisfy the
   relation [p] is instantiated to at this call.  [Some (Ok entry)]: the
   demand; [Some (Error why)]: [p] could not be instantiated, or a slot's
   sort is unknown; [None]: not such a parameter. *)
let abstract_param_entry_n (ctx : rctx) defs (cb : cbenv) (lets : launder) (g : string) (t : A.ty)
    (args : A.expr list) (a : A.expr) : (entry, string * string) result option =
  let abs = callee_abstracts ctx g in
  match abs, Option.bind (resolve_key ctx g) (Hashtbl.find_opt fn_defs_tbl) with
  | _ :: _, Some (_, fd) ->
    let nary = nary_abstracts fd abs in
    (match nary with
     | [] -> None
     | _ ->
       (match abstract_entry_of_ty ~abs t with
        | Some ent when entry_mentions nary ent ->
          let is_known = known_predicate_fn in
          let shown =
            match ent.rels with r :: _ -> pred_str r.rel_pred | [] -> first_slot_pred ent.slots
          in
          let named = named_predicate_n (callee_sig ctx defs cb) in
          let rec inst_all acc = function
            | [] -> Ok (List.rev acc)
            | p :: rest ->
              let n = Option.value ~default:2 (Refine_abstract.arity_of ~is_known fd p) in
              (match
                 instantiate_abstract_n ~stable:(stable_local ctx) ~named ~local_lambda:(local_lambda_of lets) fd p
                   n args
               with
               | Ok yq -> inst_all ((p, yq) :: acc) rest
               | Error w -> Error w)
          in
          Some
            (Result.map_error (fun w -> (shown, w)) @@ Result.bind (inst_all [] nary) (fun insts ->
                 let tyvars = slot_is_tyvar t in
                 let tyvar j = Option.value ~default:false (List.nth_opt tyvars j) in
                 let markers = elem_markers_of_expr a in
                 let marker j = Option.join (List.nth_opt markers j) in
                 match instantiate_nary_entry ~insts ~tyvar ~marker ent with
                 | Ok e when entry_mentions nary e ->
                   Error
                     (Printf.sprintf "the parameter's element type applies `%s` where it is not instantiated"
                        (String.concat "`, `" nary))
                 | Ok e ->
                   let e = of_own_entry e in
                   (* Review C4: the parameter's entry names the CALLEE's
                      parameters (`{y | p(x, y) && y > n}`): read at this
                      call's actuals, as [check_arg_elements]' ordinary arm
                      reads a declared slot ([`Any]: a demand, used once). *)
                   Result.map_error
                     (fun why -> Printf.sprintf "the parameter cannot be read at this call: %s" why)
                     (instantiate_entry_caps ~mode:`Any ~formals:(sig_of_fn fd).param_names ~args e)
                 | Error j ->
                   Error
                     (Printf.sprintf "the element type of slot %d of the argument passed to `%s` is not known here" j g)))
        | _ -> None))
  | _ -> None

(* The arity-n rule first, then the arity-1 one ([abstract_flow]): a callee
   with no arity-n abstract refinement reaches [abstract_flow] exactly as
   before. *)
let abstract_flow_any ?component ?call ~root defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (want : entry) (g : string) (args : A.expr list) =
  match abstract_flow_n ?component ?call ~root defs ctx path lets sc re cb ce ~span ~callee want g args with
  | Some v -> Some v
  | None -> abstract_flow ?component ~root defs ctx path lets sc re cb ce ~span ~callee want g args

let rec check_elements ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (want : entry)
    (a : A.expr) : bool =
  let container = want.cont and slots = want.slots in
  (* [~cb]: an element that is a call through a refined callback parameter
     (`Cons(f(h), …)` with `f : Int -> {Int | p}`) carries its codomain here
     exactly as it does in a scalar argument position (2026-09-18 plan,
     Phase 2). *)
  let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
  (* One element against one REFINED slot: as an argument. *)
  let check_one (r : string * A.expr * string option) (e : A.expr) : bool =
    let sg = elem_sig ~name:"$elem" r in
    let rp = List.hd sg.refined in
    let out = ref None in
    check_call cx ~span ~callee ~goal_scope_facts:true ~verdict_out:out sg [ e ] rp;
    !out = Some Obligation.Proved
  in
  (* One expression against one slot, whatever it holds. *)
  let check_slot (slot : elem option) (e : A.expr) : bool =
    match slot with
    | None -> true
    | Some (Refined r) -> check_one r e
    | Some (Container inner) -> check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee inner e
  in
  let recur = check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee want in
  match a with
  (* A CONSTRUCTION of this container: each field at [Param i] is checked
     against slot [i]; a [Self] field is the same container again.  Each of
     [want.rels] (multi-arg design §2.5, phase 1b) is one more obligation:
     over the constructor's one [Param] field per related slot, on a
     synthetic signature whose parameters are those fields and whose last is
     refined by the relation over the earlier ones (the shape `need_gt(k : Int,
     v : {Int | _ > k})` already checks); owed nothing when the constructor
     holds none of the related slots (`ANil`); the nested container's own
     relation when one [Within] field holds every related slot (leftovers
     phase E's rule), and a recorded skip for any other shape. *)
  | A.ECon (k, args, _)
    when (match ctor_of_adt (adt_sort_name ~arity:(List.length slots) container) k.A.txt with
          | Some kk -> Hashtbl.mem ctor_param_fields kk
          | None -> false) ->
    (* [container]'s own constructor of that name (2026-11-02). *)
    let kk = Option.get (ctor_of_adt (adt_sort_name ~arity:(List.length slots) container) k.A.txt) in
    let roles = Hashtbl.find ctor_param_fields kk in
    let fparams = Hashtbl.find_opt ctor_field_params kk in
    if List.length roles <> List.length args then true
    else
      let slot j = Option.join (List.nth_opt slots j) in
      (* A slot is DEMANDED when it is refined or a relation relates it. *)
      let demanded j = slot j <> None || List.exists (fun (r : rel) -> List.exists (fun (j', _, _) -> j' = j) r.rel_args) want.rels in
      let rel_slots (r : rel) = List.map (fun (j, _, _) -> j) r.rel_args in
      let param_fields j =
        List.filter_map (fun (role, e) -> match role with Param i when i = j -> Some e | _ -> None) (List.combine roles args)
      in
      (* A relation's slots, all mapped from the [Within] field [m] (and none
         held directly by this constructor): the relation remapped onto the
         nested container's slots. *)
      let within_rel (m : int option list) (r : rel) : rel option =
        let at j = List.find_index (( = ) (Some j)) m in
        if List.for_all (fun j -> at j <> None && param_fields j = []) (rel_slots r) then
          Some
            { r with
              rel_args =
                List.sort compare (List.map (fun (j, b, s) -> (Option.get (at j), b, s)) r.rel_args) }
        else None
      in
      let field_oks =
        List.fold_left2
          (fun (acc, fi) role e ->
            (* SOUNDNESS (multi-arg design phase 0): a field that HIDES a
               demanded parameter ([ctor_field_params]: an [Other] field
               mentioning it, or a non-identity self-reference) holds values of
               it outside every slot; it is a recorded skip, not vacuously true
               and not a recursion against the wrong slots. *)
            let hid =
              match Option.bind fparams (fun fs -> List.nth_opt fs fi) with
              | Some (ps, fty) -> (List.filter (fun (j, _) -> demanded j) ps, fty)
              | None -> ([], "")
            in
            let ok =
              match role, hid with
              | Param i, _ -> check_slot (slot i) e
              | (Self | Other), (_ :: _ as hid, fty) ->
                let names = String.concat "`, `" (List.map snd hid) in
                record_elem_skip errctx ~span:(arg_span span e) ~callee
                  ~predicate:(first_slot_pred (List.map (fun (j, _) -> slot j) hid))
                  ~what:
                    (Printf.sprintf
                       "`%s`'s field holds `%s` inside `%s`, which the element model does not see into"
                       k.A.txt names fty);
                false
              | Self, ([], _) -> recur e
              (* A field `C(args)` with role [Within] (leftovers phase E): the
                 nested container's entry, its slot [k] the demand on this
                 type's parameter [m.(k)], and every relation all of whose
                 slots it holds.  New obligations, not only facts: this is
                 where `Dq(1, [0 - 1], [])` against `Dq({Int | _ > 0})`
                 becomes a violation. *)
              | Within (c, m), _ ->
                let inner = List.map (function Some j -> slot j | None -> None) m in
                let rels = List.filter_map (within_rel m) want.rels in
                if List.for_all Option.is_none inner && rels = [] then true
                else
                  check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee
                    (normalize_entry { (entry_of_slots c inner) with rels }) e
              | Other, ([], _) -> true
            in
            (acc && ok, fi + 1))
          (true, 0) roles args
        |> fst
      in
      let within_holds (r : rel) =
        List.exists (function Within (_, m) -> within_rel m r <> None | _ -> false) roles
      in
      let rel_ok (r : rel) : bool =
        let fields = List.map (fun j -> param_fields j) (rel_slots r) in
        let touched_within =
          List.exists
            (function
              | Within (_, m) -> List.exists (fun j -> List.mem (Some j) m) (rel_slots r)
              | _ -> false)
            roles
        in
        if List.for_all (fun fs -> List.length fs = 1) fields && not touched_within then begin
          (* The synthetic relational signature: one parameter per related
             slot, named by the relation's binder (the one spelled `_`, if
             any, last, so it is the refined parameter's own binder). *)
          let named = List.map2 (fun (j, b, m) fs -> (j, b, m, List.hd fs)) r.rel_args fields in
          let named =
            let blank, rest = List.partition (fun (_, b, _, _) -> b = "_") named in
            rest @ blank
          in
          let last = List.nth named (List.length named - 1) in
          let _, lb, lm, _ = last in
          let sg =
            { param_names = List.map (fun (_, b, _, _) -> b) named
            ; param_str = List.map (fun (_, _, m, _) -> m = Some str_sort) named
            ; param_scalar = List.map (fun (_, _, m, _) -> scalar_sort_or_int m) named
            ; param_tys = List.map (fun _ -> None) named
            ; refined = [ { idx = List.length named - 1; binder = lb; pred = r.rel_pred; sort = lm } ]
            ; ret = None
            ; ret_sort = None
            ; ret_ty = None }
          in
          (* The fields in slot order, for the label. *)
          let shown = List.map (fun fs -> pred_str (List.hd fs)) fields in
          let entry_label = Printf.sprintf "the entry (%s) passed to `%s`" (String.concat ", " shown) callee in
          let out = ref None in
          check_call cx ~span ~callee ~goal_scope_facts:true ~entry_label ~verdict_out:out sg
            (List.map (fun (_, _, _, e) -> e) named) (List.hd sg.refined);
          !out = Some Obligation.Proved
        end
        else if List.for_all (fun fs -> fs = []) fields && not touched_within then true
        else if List.for_all (fun fs -> fs = []) fields && within_holds r then true
        else begin
          record_elem_skip errctx ~span ~callee ~predicate:(pred_str r.rel_pred)
            ~what:
              (Printf.sprintf
                 "`%s` does not hold exactly one value for each slot the relation relates, so the \
                  construction is not one entry"
                 k.A.txt);
          false
        end
      in
      let rel_oks = List.map rel_ok want.rels in
      field_oks && List.for_all Fun.id rel_oks
  (* Any other expression whose container entry is known — a variable in the
     container env, or (2026-09-18 plan, Phase 1) a call the parametric rule
     or a proved declared return resolves ([container_entry_of_expr]):
     element subtyping slot by slot.  A refined slot against a refined slot
     is the implication on a fresh `$elem`; a slot the source promises
     nothing about is a recorded skip; nested containers slot-to-slot are a
     recorded skip too (§2b covers literals and `match` facts; a symbolic
     nested element has no scalar stand-in). *)
  | _ ->
    let xsp, x =
      match a with
      | A.EVar { A.txt = x; A.span = xsp } -> (xsp, x)
      | A.EApp (A.EVar { A.txt = f; _ }, _, _) -> (arg_span span a, f ^ "(…)")
      | _ -> (arg_span span a, "this value")
    in
    (match container_entry_of_expr ctx defs cb ce a with
     | Some have when have.cont = container -> entry_implies cx errctx ~span:xsp ~callee ~subject:x ~have ~want
     | _ ->
       (match a with
        | A.EVar { A.txt = xv; _ } ->
          (* A name let-bound to a call with an abstract element return
             (`let zs = List.filter(ys, fn y -> y > 0)`): re-examine that call
             here.  [lets] retires the record when [xv] or any name the call
             mentions is rebound, so the call still denotes [xv]'s value. *)
          let no_entry () =
            record_elem_skip errctx ~span:xsp ~callee ~predicate:(first_slot_pred slots)
              ~what:(Printf.sprintf "the elements of `%s` are not known to satisfy it (no declared element refinement in scope)" x);
            false
          in
          (* [xv] as an entry: Refined-vs-Refined against the demand, exactly
             as a [contenv] variable. *)
          let as_entry (entry : entry) : bool =
            check_elements ~root errctx defs ctx path lets sc re cb ((xv, entry) :: ce) ~span ~callee want a
          in
          (match List.assoc_opt xv lets with
           (* A component of a destructured call (`let (yes, no) = g(…)`, or a
              single-arm tuple `match`; leftovers design 2026-10-18 §5.4):
              the tuple self-hypothesis, then the abstract instantiation of
              that component, then the callee's proved declared tuple return. *)
           | Some (A.EApp (A.EVar { A.txt = "$tuple_proj"; _ }, [ A.ELit (A.LitInt i, _); A.ELit (A.LitInt n, _); A.EApp (A.EVar { A.txt = g; _ }, args, _) ], _))
             when tuple_arity ctx defs cb g = Some n ->
             (match tuple_self_hyp ctx cb g args n with
              | Some h ->
                (match List.nth_opt h i with Some (Some entry) -> as_entry entry | _ -> no_entry ())
              | None ->
                (match
                   abstract_flow_any ~component:i ~root defs ctx path lets sc re cb ce ~span:xsp ~callee want g
                     args
                 with
                 | Some v -> record_abstract_verdict errctx ~span:xsp ~callee ~predicate:(first_slot_pred slots) v
                 | None ->
                   (match declared_tuple_return ~args ctx cb g with
                    | Some d when List.length d = n ->
                      (match List.nth_opt d i with Some (Some entry) -> as_entry entry | _ -> no_entry ())
                    | _ -> no_entry ())))
           | Some (A.EApp (A.EVar { A.txt = g; _ }, args, _) as call) ->
             (match
                abstract_flow_any ~call ~root defs ctx path lets sc re cb ce ~span:xsp ~callee want g args
              with
              | Some v -> record_abstract_verdict errctx ~span:xsp ~callee ~predicate:(first_slot_pred slots) v
              | None -> no_entry ())
           | _ -> no_entry ())
        | A.EApp (A.EVar { A.txt = g; _ }, args, _) ->
          (match
             abstract_flow_any ~call:a ~root defs ctx path lets sc re cb ce ~span:xsp ~callee want g args
           with
           | Some v ->
             record_abstract_verdict errctx ~span:xsp ~callee ~predicate:(first_slot_pred slots) v
           | None ->
          match
             demand_flow ~root errctx defs ctx path lets sc re cb ce ~span ~callee want g args
           with
           | `Proved ->
             Obligation.record
               { Obligation.span = xsp; callee; predicate = first_slot_pred slots
               ; verdict = Obligation.Proved; kind = Obligation.Precondition; inst = None };
             true
           | `Unproved reason ->
             record_param_skip errctx ~span:xsp ~callee ~predicate:(first_slot_pred slots) ~reason;
             false
           | `Na ->
             record_elem_skip errctx ~span ~callee ~predicate:(first_slot_pred slots)
               ~what:"the container is neither a literal nor a value with a known element refinement";
             false)
        | _ ->
          record_elem_skip errctx ~span ~callee ~predicate:(first_slot_pred slots)
            ~what:"the container is neither a literal nor a value with a known element refinement";
          false))

(* ── Demand-driven instantiation (2026-09-18 plan, Phase 3; design §4) ─────
   `sum_pos(List.map(ys, fn y -> y * y + 1))`: the call's result has no
   element refinement of its own, but the position it flows into DEMANDS one.
   Match the callee's declared return against the demanded entry to get the
   demand [D(b)] on each of its type variables, then discharge [D(b)] on
   every SOURCE of [b] ([sources_of]): by parametricity (P1/P2,
   [parametric_ok]) a [b] in the result entered through one of them.

   - [Src_bare i]: the argument meets [D] as a scalar precondition;
   - [Src_elem (i, path)]: the argument's elements meet [D] at [path];
   - [Src_cod (i, path)]: the callable passed there returns values meeting
     [D] (an inline lambda tail by tail — with its parameter's domain fact,
     [lambda_domain_params] — or a named callable through its proved return).

   Each source is checked in a SCRATCH ledger with a throwaway error
   context: the sources are sub-steps of one obligation, recorded once by the
   caller.  `Na: the rule does not apply (fall back to the plain skip);
   `Proved; `Unproved with the account of the first source that did not
   prove — never a violation (design §4.3). *)
and demand_flow ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (want : entry)
    (g : string) (args : A.expr list) : [ `Na | `Proved | `Unproved of Obligation.reason ] =
  let container = want.cont and slots = want.slots in
  (* Every sub-check reports into a throwaway context ([discharge_pairs]'):
     the caller records the one obligation this call owes. *)
  ignore errctx;
  match callee_sig ctx defs cb g with
  | Some sg when List.length sg.param_tys = List.length args ->
    (match Option.map strip_ty sg.ret_ty with
     | Some (A.TyCon (rc, rargs)) when rc.A.txt = container && List.length rargs = List.length slots ->
       (* The demand on each type variable of the declared return, and the
          type variables each demanded RELATION relates (at any nesting
          level; [None]: a related slot that is not a bare type variable). *)
       let pairs = ref [] and shape_ok = ref true and rel_vars = ref [] in
       let note_rels (targs : A.ty list) (rels : rel list) =
         List.iter
           (fun (r : rel) ->
             rel_vars :=
               List.map
                 (fun (j, _, _) ->
                   match Option.map strip_ty (List.nth_opt targs j) with
                   | Some (A.TyVar b) -> Some b.A.txt
                   | _ -> None)
                 r.rel_args
               :: !rel_vars)
           rels
       in
       let rec pair (t : A.ty) (d : elem) =
         match strip_ty t, d with
         | A.TyVar b, d -> pairs := (b.A.txt, d) :: !pairs
         | A.TyCon (c, targs), Container { cont = c'; slots = dslots; rels }
           when c.A.txt = c' && List.length targs = List.length dslots ->
           note_rels targs rels;
           List.iter2 (fun t d -> Option.iter (pair t) d) targs dslots
         | _ -> shape_ok := false
       in
       List.iter2 (fun t d -> Option.iter (pair t) d) rargs slots;
       note_rels rargs want.rels;
       if (not !shape_ok) || (!pairs = [] && !rel_vars = []) then `Na
       (* A demanded RELATION through a call (multi-arg design §2.5,
          phase 1b).  Parametricity carries a slot fact (every [v] of the
          result entered through a source of [v]) but not a relation: a
          function parametric in [k] and [v] may pair the [k] of one entry
          with the [v] of another (`ACons(k1, v2, …)` from two cells), so even
          a single common source does not discharge it.  Always [`Unproved],
          a recorded skip, never a drop and never a proof. *)
       else if !rel_vars <> [] then begin
         let vs = List.rev !rel_vars in
         let names = List.sort_uniq compare (List.filter_map Fun.id (List.concat vs)) in
         let quoted = List.map (fun n -> "`" ^ n ^ "`") names in
         let between =
           match List.rev quoted with
           | [] -> "its slots"
           | [ a ] -> a
           | last :: rest -> String.concat ", " (List.rev rest) ^ " and " ^ last
         in
         let single_source =
           List.for_all (List.for_all Option.is_some) vs
           &&
           match List.map (fun b -> sources_of sg b) names with
           | Some [ Src_elem (i, [ (c, _) ]) ] :: rest ->
             List.for_all (function Some [ Src_elem (i', [ (c', _) ]) ] -> i' = i && c' = c | _ -> false) rest
           | _ -> false
         in
         `Unproved
           (Obligation.Parametric_source_unproved
              (if single_source then
                 Printf.sprintf
                   "a relation between %s is not preserved through `%s`: a function parametric in \
                    them may pair the components of different entries"
                   between g
               else
                 Printf.sprintf "a relation between %s cannot be traced through separate sources" between))
       end
       else if not (parametric_ok ctx g (List.sort_uniq compare (List.map fst !pairs))) then
         `Unproved
           (Obligation.Parametric_source_unproved
           (Printf.sprintf
              "`%s` is not known to be parametric in its element type (its body may create \
               elements, or its declared type variables are not what it really takes), so \
               the demanded element refinement cannot be traced to its arguments"
              g))
       else
         (match discharge_pairs ~root defs ctx path lets sc re cb ce ~span ~callee g sg args !pairs with
          | `Proved -> `Proved
          | `Unproved w -> `Unproved w)
     (* A BARE type variable return (fold-invariants design phase 2, §3.1's
        last row): `sum_pos(fold_left(pos, Nil, fn (acc, x) -> Cons(x, acc)))`.
        The call's value is a [container] here (this is a container
        position, and the typechecker instantiated [b] to it), so the whole
        demand is [b]'s: [(b, Container want)].  Same gates as
        above (P1/P2) and the same discharge, every source of [b]; a callback
        parameter typed [b] assumes the entry ([invariant_params]). *)
     | Some (A.TyVar b) ->
       if not (parametric_ok ctx g [ b.A.txt ]) then
         `Unproved
           (Obligation.Parametric_source_unproved
              (Printf.sprintf
                 "`%s` is not known to be parametric in its return type (its body may create \
                  the value, or its declared type variables are not what it really takes), so \
                  the demanded element refinement cannot be traced to its arguments"
                 g))
       else
         (match
            discharge_pairs ~root defs ctx path lets sc re cb ce ~span ~callee g sg args
              [ (b.A.txt, Container want) ]
          with
          | `Proved -> `Proved
          | `Unproved w -> `Unproved w)
     | _ -> `Na)
  | _ -> `Na

(* The [call_ctx] the walk discharges a precondition in: [postcond_param]
   for nested calls, and the scalar demand entry point ([scalar_demand]) for
   a call subject that does not reflect.  Every site that has a container env
   builds its context here; the closure captures [ctx]/[cb]/[ce], so a site
   whose channels are shadowed (a lambda tail, a `let` annotation) builds its
   own from the shadowed ones rather than reusing an outer context. *)
and cx_of ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv) : call_ctx =
  { root; errctx; postcond = postcond_param ~cb ctx defs ce; path; lets; sc; re; binds = ctx.binds
  ; demand = Some (fun cx ~span e d -> scalar_demand ~root defs ctx cb ce cx ~span e d) }

(* ── The scalar demand entry point (design 2026-10-18 element-flow
   follow-ups, phase 2, §3) ─────────────────────────────────────────────
   A scalar obligation [d] on a call subject `g(args)` that did not reflect
   (no proved declared return; [check_call]'s unreflectable-subject arm).
   When [g]'s declared return, refinement-stripped, is a bare type variable
   [v] and [g] is parametric in it (P1/P2, [parametric_ok]), every value the
   call can return entered through a source of [v]; [d] holds of the result
   when it holds of every source ([discharge_pairs] with [(v, Refined d)],
   the container rule's own discharge).  [`Na] (the skip stays as it was)
   unless:

   - [d] is CLOSED: a predicate naming another of the callee's parameters is
     in the callee's namespace, not the subject's (design §3.1, v1);
   - [g] resolves to a top-level definition ([resolve_key]): a callback or a
     local has no body to read parametricity from, and keeps its old skip.

   A source that does not meet [d] is [`Unproved], a skip, never a
   violation (§3.4).  Recursion through a nested subject is structural: every
   source is a strict subexpression of [e]. *)
and scalar_demand ~root defs (ctx : rctx) (cb : cbenv) (ce : contenv) (cx : call_ctx)
    ~(span : A.span) (e : A.expr) ((b0, p, _) as d : string * A.expr * string option)
  : [ `Na | `Proved | `Unproved of Obligation.reason ] =
  match e with
  | A.EApp (A.EVar { A.txt = g; _ }, args, _)
    when classify_pred b0 [] p = Closed && resolve_key ctx g <> None ->
    (match callee_sig ctx defs cb g with
     | Some sg when List.length sg.param_tys = List.length args ->
       (match Option.map strip_ty sg.ret_ty with
        | Some (A.TyVar v) when not (parametric_ok ctx g [ v.A.txt ]) ->
          `Unproved
            (Obligation.Parametric_source_unproved
            (Printf.sprintf
               "`%s` is not known to be parametric in its return type (its body may create \
                the value, or its declared type variables are not what it really takes), so \
                the demanded refinement cannot be traced to its arguments"
               g))
        | Some (A.TyVar v) ->
          (* The channels [check_call] was given, not the ones [ctx] was
             built with. *)
          let ctx = { ctx with binds = cx.binds } in
          let by_demand args =
            match
              discharge_pairs ~root defs ctx cx.path cx.lets cx.sc cx.re cb ce ~span ~callee:g g sg args
                [ (v.A.txt, Refined d) ]
            with
            | `Proved -> `Proved
            | `Unproved w -> `Unproved w
          in
          (* An annotated accumulator (fold-invariants phase 4): check its
             invariant [I], then [I] => [d].  Failing either, [d] is tried as
             the invariant on its own (phase 1) over the arguments with the
             annotation erased: the annotation is not assumed, and [d]'s
             hypothesis needs nothing from it. *)
          (match annotated_acc_of ctx defs cb ~span g sg args with
           | None -> by_demand args
           | Some aa ->
             let via_inv =
               match annotated_invariant ~root defs ctx cx.path cx.lets cx.sc cx.re cb ce ~span g sg aa with
               | `Proved -> implied_by ~root defs ctx cx cb ce ~span ~callee:g aa.aa_inv d
               | `Unproved _ -> false
             in
             if via_inv then `Proved else by_demand aa.aa_args)
        | _ -> `Na)
     | _ -> `Na)
  | _ -> `Na

(* The annotated accumulator's own obligation (phase 4): its invariant [I]
   is the demand on [b], discharged by the phase-1 judgment over the
   arguments with the annotation erased ([annotated_acc_of]: base, and the
   step with [I] hypothesised of every [b]-typed parameter).  A refuted base
   or step is a skip with the accumulator reasons, never a violation (§3.5:
   the base is data dependent, the method incomplete). *)
and annotated_invariant ~root defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) (g : string) (sg : fn_sig) (aa : annotated_acc)
  : [ `Proved | `Unproved of Obligation.reason ] =
  discharge_pairs ~root defs ctx path lets sc re cb ce ~span ~callee:g g sg aa.aa_args
    [ (aa.aa_var, Refined aa.aa_inv) ]

(* Does a value known only to meet [inv] meet [d]?  One query over a fresh
   `$r` carrying [inv], against a scratch ledger and a throwaway error
   context, like [discharge_pairs]' sub-checks. *)
and implied_by ~root defs (ctx : rctx) (cx : call_ctx) (cb : cbenv) (ce : contenv) ~(span : A.span)
    ~(callee : string) (inv : string * A.expr * string option) (d : string * A.expr * string option) : bool =
  let errctx = Err.create () in
  let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
  Fun.protect
    ~finally:(fun () ->
      strict_verified := saved_strict;
      unverified_hinted := saved_hinted)
    (fun () ->
      Obligation.with_scratch (fun () ->
          strict_verified := false;
          let cx0 = cx_of ~root errctx defs ctx cx.path cx.lets cx.sc cx.re cb ce in
          let cx' = { cx0 with sc = ("$r", inv) :: scope_shadow cx.sc [ "$r" ] } in
          let sg1 = elem_sig ~name:"$elem" d in
          let out = ref None in
          check_call cx' ~span ~callee ~goal_scope_facts:true ~verdict_out:out sg1
            [ A.EVar { A.txt = "$r"; A.span = A.dummy_span } ]
            (List.hd sg1.refined);
          !out = Some Obligation.Proved))

(* [demand_flow]'s source discharge, given the demanded (type variable,
   demand) pairs of [g]'s declared return: every source of each variable
   ([sources_of]) must meet its demand.  Shared with the scalar entry point
   (design 2026-10-18 element-flow follow-ups §3.2), so both run one
   discharge under one scratch-ledger discipline.  The caller has already
   checked P1/P2 ([parametric_ok]) for the variables in [pairs]. *)
and discharge_pairs ~root defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (g : string) (sg : fn_sig) (args : A.expr list)
    (pairs : (string * elem) list) : [ `Proved | `Unproved of Obligation.reason ] =
  (* Every sub-check reports into a throwaway context: the caller records the
     one obligation this call owes. *)
  let errctx = Err.create () in
         (* The entry a parameter type carries when [b] is demanded to meet [d]. *)
         let rec entry_with (t : A.ty) (b : string) (d : elem) : entry option =
           match strip_ty t with
           | A.TyCon (c, targs) when is_container_type c.A.txt ->
             Some
               (entry_of_slots c.A.txt
                  (List.map
                     (fun ta ->
                       match strip_ty ta with
                       | A.TyVar w when w.A.txt = b -> Some d
                       | ta' when List.mem b (ty_vars [] ta') ->
                         Option.map (fun inner -> Container inner) (entry_with ta' b d)
                       | _ -> None)
                     targs))
           | _ -> None
         in
         let cx0 = cx_of ~root errctx defs ctx path lets sc re cb ce in
         (* One scalar demand against one expression, in the environment given. *)
         let scalar_ok cx (r : string * A.expr * string option) (e : A.expr) : [ `P | `U | `V ] =
           let sg1 = elem_sig ~name:"$elem" r in
           let out = ref None in
           check_call cx ~span ~callee:g ~goal_scope_facts:true ~verdict_out:out sg1 [ e ] (List.hd sg1.refined);
           match !out with
           | Some Obligation.Proved -> `P
           | Some Obligation.Violated -> `V
           | _ -> `U
         in
         let ok_of b = if b then `P else `U in
         (* The accumulator-invariant rule (design 2026-10-18 fold-accumulator
            invariants) may assume a demand of a callback's parameters only
            for a callee whose recorded body is what runs
            ([invariant_callee_ok]); its callers have checked P1/P2. *)
         let hyp_ok = invariant_callee_ok ctx g in
         (* A lambda's tails against a demand on its result, with its
            parameter shadowing (and, where the element rule allows, carrying
            its domain fact).  [ps0] are the outer lambda's own parameters,
            [ps] the peeled ones ([peel_lambda]; [ps0] itself when nothing was
            peeled) and [body] the innermost body.  The element facts are
            [lambda_domain_params]', over every peeled parameter (phase 2).
            Then every parameter typed with a demanded variable assumes its
            demand ([invariant_params]): a scalar one as its annotation, a
            container one as a container-env entry.
            Returns the verdict and, when the hypothesis was declined, why. *)
         let lambda_ok (i : int) (ps0 : A.param list) (ps : A.param list) (body : A.expr) (want : [ `S of string * A.expr * string option | `C of entry ]) =
           (* A parameter's OWN refinement annotation is not assumed: nothing
              checks it here (the callee's domain is a type variable, so no
              pass-site obligation exists), and assuming it proved
              `need_pos(foldl(xs, 1, fn (acc : {Int | _ > 100}, x) -> acc - 50))`
              (false: `foldl([5], 1, …)` is -49).  Only the facts given below
              are. *)
           let orig = ps in
           (* Element facts for every parameter, peeled inner ones included
              (phase 2: `fn a -> fn x -> …` gives `x` its position's fact). *)
           let ps =
             match
               lambda_domain_params
                 ?peeled:(if List.length ps > List.length ps0 then Some ps else None)
                 ctx defs cb ce g sg args i
             with
             | Some ps' -> ps'
             | None -> List.map erase_param_refinements ps
           in
           let ps, hyp_entries, declined =
             if not hyp_ok then (ps, [], None)
             else
               match invariant_params sg i pairs orig body with
               | Ok (hyp, entries, _) ->
                 (* Overlay: a parameter [invariant_params] annotated takes
                    the hypothesis; the rest keep their element fact or
                    nothing.  Disjoint by construction (a domain is a demanded
                    variable or an element-agreed one, never both).  A
                    container hypothesis is an entry, added below. *)
                 ( List.map2
                     (fun ((h : A.param), (o : A.param)) (p : A.param) -> if h != o then h else p)
                     (List.combine hyp orig) ps
                 , entries
                 , None )
               | Error why -> (ps, [], Some why)
           in
           let names = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
           let ctx' = local_shadow ~spans:(param_spans ps) ctx names in
           let sc' = List.fold_left scope_add_param (scope_shadow sc names) ps in
           let cb' = List.fold_left cb_add_param (cb_shadow cb names) ps in
           (* A container hypothesis goes in AFTER the parameters are bound:
              its slots are in the caller's namespace (no lambda parameter is
              free in them, [invariant_params]' shadowing guard), and its key
              is the parameter itself.  A hypothesised parameter is erased of
              its own annotation, so [cont_add_params] gave it no entry. *)
           let ce' = hyp_entries @ cont_add_params ce ps in
           let lets' = launder_shadow lets names in
           (* Every tail is checked in the LAMBDA-level env, so a tail naming
              something bound on the way down (`fn y -> let k = 0 - 5; k`)
              would read the CALLER's `k`: not checked, never proved
              ([lambda_tail_rebinds]). *)
           let results =
             List.map
               (fun (p, t, bound) ->
                 if lambda_tail_rebinds bound t <> None then `U
                 else
                 (* The tail mentions no inner binder; its path may, and the
                    lambda-level env would read it as the outer name. *)
                 let p = rename_path bound p in
                 match want with
                 | `S r ->
                   (* The lambda's own env, in the hook too: a tail call
                      over the lambda's parameter must not read the caller's
                      binding of that name. *)
                   scalar_ok (cx_of ~root errctx defs ctx' p lets' sc' re cb' ce') r t
                 | `C entry ->
                   ok_of (check_elements ~root errctx defs ctx' p lets' sc' re cb' ce' ~span ~callee entry t))
               (tails_bound (path_shadow path names) [] body)
           in
           ((if List.mem `V results then `V else if List.for_all (( = ) `P) results then `P else `U), declined)
         in
         (* A NAMED callable passed as argument [i] contributes its declared
            return (scalar, or proved element return) only when each of its
            refined parameters is met by what [g] hands it there (review of
            the fold phase 1 commit): its return is proved ASSUMING those
            refinements, and at a type-variable domain no pass site obliges
            them.  `need_pos(fold_left(ys, 1, dec2))` with `dec2(a : {Int | _
            > 100}, _x) : {Int | _ > 0} do a - 50 end` was proved; it is -49
            on `[5]`.  A position may assume: the demand [D] of a demanded
            variable (the invariant hypothesis, [hyp_ok] only; the same
            induction step a lambda's parameter takes), or the agreed element
            refinement of its variable ([lambda_domain_facts]).  Anything
            else, a precondition naming another parameter, or an arity that
            does not match the chain, declines. *)
         let named_preconds (i : int) (f : string) (fsg : fn_sig) : (unit, string) result =
           if fsg.refined = [] then Ok ()
           else
             match Option.join (List.nth_opt sg.param_tys i) with
             | None -> Error (Printf.sprintf "`%s`'s parameters cannot be matched to what `%s` passes" f g)
             | Some t ->
               let doms, _ = arrow_chain t in
               if List.length doms <> List.length fsg.param_names then
                 Error (Printf.sprintf "`%s`'s parameters cannot be matched to what `%s` passes" f g)
               else
                 let efacts = lambda_domain_facts ctx defs cb ce g sg args i in
                 let pname (rp : rparam) =
                   match List.nth_opt fsg.param_names rp.idx with
                   | Some n when n <> callback_param_name -> Printf.sprintf " on `%s`" n
                   | _ -> ""
                 in
                 let unmet (rp : rparam) =
                   Printf.sprintf "the precondition `%s` of `%s`%s is not known to hold of what `%s` passes it"
                     (pred_str rp.pred) f (pname rp) g
                 in
                 let check (rp : rparam) : (unit, string) result =
                   if classify_pred rp.binder [] rp.pred <> Closed then Error (unmet rp)
                   else
                     let fact =
                       match Option.map strip_ty (List.nth_opt doms rp.idx) with
                       | Some (A.TyVar v) ->
                         (match List.assoc_opt v.A.txt pairs with
                          | Some (Refined dq) when hyp_ok -> Some dq
                          | _ -> List.assoc_opt rp.idx efacts)
                       | _ -> None
                     in
                     match fact with
                     | None -> Error (unmet rp)
                     | Some q ->
                       let sc' = ("$p", q) :: scope_shadow sc [ "$p" ] in
                       (match
                          scalar_ok { cx0 with sc = sc' } (rp.binder, rp.pred, rp.sort)
                            (A.EVar { A.txt = "$p"; A.span = A.dummy_span })
                        with
                        | `P -> Ok ()
                        | `U | `V -> Error (unmet rp))
                 in
                 List.fold_left (fun acc rp -> match acc with Ok () -> check rp | e -> e) (Ok ()) fsg.refined
         in
         let discharge (b : string) (d : elem) (src : source)
             : [ `P | `U | `V ] * string
               * [ `Captured of string | `Declined of string | `Precond of string ] option =
           let describe i = Printf.sprintf "argument %d of `%s`" (i + 1) g in
           match src with
           | Src_bare i ->
             let e = List.nth args i in
             (match d with
              | Refined r -> (scalar_ok cx0 r e, describe i, None)
              | Container en ->
                (ok_of (check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee en e), describe i, None))
           | Src_elem (i, _) ->
             let e = List.nth args i in
             (match Option.bind (Option.join (List.nth_opt sg.param_tys i)) (fun t -> entry_with t b d) with
              | Some entry ->
                (ok_of (check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee entry e),
                 Printf.sprintf "the elements of %s" (describe i), None)
              | None -> (`U, describe i, None))
           | Src_cod (i, path_in_cod) ->
             let e = List.nth args i in
             let cod =
               match Option.map arrow_chain (Option.join (List.nth_opt sg.param_tys i)) with
               | Some (_ :: _, res) -> Some res
               | _ -> None
             in
             let chain =
               match Option.map arrow_chain (Option.join (List.nth_opt sg.param_tys i)) with
               | Some (doms, _) -> List.length doms
               | None -> 0
             in
             let want =
               match path_in_cod, d, cod with
               | [], Refined r, _ -> Some (`S r)
               | [], Container en, _ -> Some (`C en)
               | _, _, Some cod -> Option.map (fun en -> `C en) (entry_with cod b d)
               | _ -> None
             in
             let what = Printf.sprintf "the results of the function passed as %s" (describe i) in
             (* The capture guard: the demand is in the caller's namespace,
                and a lambda parameter spelled like a name it mentions would
                read it as the parameter (`need_lt(map(ys, fn n -> n - 1), n)`
                proved `n - 1 < n`; design 2026-10-18 element-flow
                follow-ups, row z5).  Over EVERY peeled parameter: an inner
                `fn a -> fn n -> …` binds `n` around the innermost body. *)
             let captured (ps : A.param list) w =
               let names = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
               List.find_opt
                 (fun n ->
                   match w with
                   | `S (b, p, _) -> n <> b && expr_mentions [ n ] p
                   | `C entry -> elem_entry_mentions [ n ] entry)
                 names
             in
             (* A curried lambda whose nesting adds up to the chain is read as
                one lambda of all its parameters (§3.3). *)
             let peeled =
               match e with
               | A.ELam (ps, body, _) ->
                 (match peel_lambda chain ps body with
                  | Some (all, inner) -> Some (ps, all, inner)
                  | None -> Some (ps, ps, body))
               | _ -> None
             in
             (match want, peeled with
              | None, _ -> (`U, what, None)
              | Some w, Some (_, all, _) when captured all w <> None ->
                let n = Option.get (captured all w) in
                ( `U
                , Printf.sprintf "%s (the lambda's parameter `%s` shadows a name the demanded refinement mentions)"
                    what n
                , Some
                    (`Captured
                       (Printf.sprintf "the lambda's parameter `%s` shadows a name the demanded refinement mentions" n)) )
              | Some w, Some (ps0, all, inner) ->
                let v, declined = lambda_ok i ps0 all inner w in
                (v, what, Option.map (fun why -> `Declined why) declined)
              | Some (`S r), None ->
                (match e with
                 | A.EVar { A.txt = f; A.span = fsp } ->
                   (match callee_sig ctx defs cb f with
                    | Some ({ ret = Some (rb, rq); ret_sort = rsrt; param_names; _ } as fsg)
                      when classify_pred rb [] rq = Closed || param_names = [ callback_param_name ] ->
                      (match named_preconds i f fsg with
                       | Error why -> (`U, what, Some (`Precond why))
                       | Ok () ->
                         let sc' = ("$r", (rb, rq, rsrt)) :: scope_shadow sc [ "$r" ] in
                         (scalar_ok { cx0 with sc = sc' } r (A.EVar { A.txt = "$r"; A.span = fsp }), what, None))
                    | _ -> (`U, what, None))
                 | _ -> (`U, what, None))
              | Some (`C entry), None ->
                (match e with
                 | A.EVar { A.txt = f; A.span = fsp } ->
                   (match declared_elem_return ctx cb f with
                    | Some fe ->
                      (match
                         match callee_sig ctx defs cb f with
                         | Some fsg -> named_preconds i f fsg
                         | None -> Error (Printf.sprintf "`%s` has no signature to read its preconditions from" f)
                       with
                       | Error why -> (`U, what, Some (`Precond why))
                       | Ok () ->
                         let ce' = (f, fe) :: cont_shadow ce [ f ] in
                         (ok_of (check_elements ~root errctx defs ctx path lets sc re cb ce' ~span:fsp ~callee entry e), what, None))
                    | None -> (`U, what, None))
                 | _ -> (`U, what, None)))
         in
         (* An ACCUMULATOR: a demanded variable (a scalar demand, or since
            phase 2 a container one) that some callback source also consumes
            (a domain of its arrow chain is exactly the variable).  Its
            unproved sources are reported as the base or the
            step (§3.4) rather than as a plain parametric source; only where
            the hypothesis was available at all ([hyp_ok]). *)
         let consumes (b : string) (i : int) =
           match Option.join (List.nth_opt sg.param_tys i) with
           | Some t ->
             List.exists
               (fun dom -> match strip_ty dom with A.TyVar v -> v.A.txt = b | _ -> false)
               (fst (arrow_chain t))
           | None -> false
         in
         let accumulator (b : string) (_ : elem) (srcs : source list) =
           hyp_ok && List.exists (function Src_cod (i, _) -> consumes b i | _ -> false) srcs
         in
         let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
         let verdicts =
           Fun.protect
             ~finally:(fun () ->
               strict_verified := saved_strict;
               unverified_hinted := saved_hinted)
             (fun () ->
               Obligation.with_scratch (fun () ->
                   strict_verified := false;
                   List.concat_map
                     (fun (b, d) ->
                       match sources_of sg b with
                       | None | Some [] ->
                         [ (`U, Printf.sprintf "some way a value of `%s` enters `%s` cannot be traced" b g, None, `Plain) ]
                       | Some srcs ->
                         let acc = accumulator b d srcs in
                         List.map
                           (fun src ->
                             let v, what, declined = discharge b d src in
                             let kind =
                               if not acc then `Plain
                               else
                                 match src with
                                 | Src_cod (i, _) when consumes b i -> `Step i
                                 | Src_cod _ -> `Base `Cod
                                 | Src_bare i -> `Base (`Arg i)
                                 | Src_elem _ -> `Base `Elems
                             in
                             (v, what, declined, kind))
                           srcs)
                     pairs))
         in
         (match List.find_opt (fun (v, _, _, _) -> v <> `P) verdicts with
          | None -> `Proved
          | Some (v, what, declined, kind) ->
            let plain what =
              if v = `V then Printf.sprintf "%s can fail it for some input" what
              else Printf.sprintf "%s is not known to satisfy it" what
            in
            (match kind with
             | `Plain ->
               (* A declined hypothesis is named; a capture is already in
                  [what], as it was before the hypothesis existed. *)
               `Unproved
                 (Obligation.Parametric_source_unproved
                    (match declined with
                     | Some (`Declined why) ->
                       Printf.sprintf "%s; no invariant was assumed of it, because %s" (plain what) why
                     | Some (`Precond why) -> Printf.sprintf "%s: %s" (plain what) why
                     | Some (`Captured _) | None -> plain what))
             | `Base i ->
               (* The initial value named and rendered: "the initial value `0`
                  (argument 2 of `List.fold_left`)"; a `reduce`'s base is its
                  elements. *)
               let base =
                 match i with
                 | `Arg i ->
                   let shown = pred_str (List.nth args i) in
                   if shown <> "<predicate>" then
                     Printf.sprintf "the initial value `%s` (%s)" shown what
                   else Printf.sprintf "the initial value (%s)" what
                 | `Elems -> Printf.sprintf "the accumulator's first values (%s)" what
                 | `Cod -> Printf.sprintf "a starting value of the accumulator (%s)" what
               in
               `Unproved (Obligation.Accumulator_base_unproved (plain base))
             | `Step i ->
               let fn = Printf.sprintf "the function passed as argument %d of `%s`" (i + 1) g in
               `Unproved
                 (Obligation.Accumulator_step_unproved
                    (match declined with
                     | Some (`Precond why) -> Printf.sprintf "%s: %s" (plain fn) why
                     | Some (`Declined why | `Captured why) ->
                       Printf.sprintf "%s; no invariant was assumed of it, because %s" (plain fn) why
                     | None when v = `V ->
                       Printf.sprintf
                         "%s can break it: given an accumulator that satisfies it, some result does not"
                         fn
                     | None ->
                       Printf.sprintf
                         "%s is not known to preserve it: given an accumulator that satisfies it, its \
                          result was not proved to"
                         fn))))

(* One TAIL of a function whose return is a TUPLE of element-refined
   components (leftovers design 2026-10-18 §5.2), against those components:
   - a tuple of the right arity: each component by [check_elements];
   - a call: per component, the tuple self-hypothesis ([tuple_self_hyp]),
     else the abstract instantiation of that component ([abstract_flow
     ~component]), else the callee's proved declared tuple return;
   - anything else (a variable, a `match` result bound earlier): a recorded
     skip.  Returns whether every component was proved. *)
let rec check_ret_elems ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (comps : entry option list)
    (t : A.expr) : bool =
  let n = List.length comps in
  let first_pred () =
    match List.find_map Fun.id comps with Some e -> first_slot_pred e.slots | None -> "<element refinement>"
  in
  let untraced what =
    record_elem_skip errctx ~span:(arg_span span t) ~callee ~predicate:(first_pred ()) ~what;
    false
  in
  let each (f : int -> entry -> bool) : bool =
    List.fold_left
      (fun (acc, i) c ->
        match c with
        | None -> (acc, i + 1)
        | Some er ->
          let ok = f i er in
          (acc && ok, i + 1))
      (true, 0) comps
    |> fst
  in
  match t with
  | A.EAnnot (e, _, _) -> check_ret_elems ~root errctx defs ctx path lets sc re cb ce ~span ~callee comps e
  | A.ETuple (es, _) when List.length es = n ->
    each (fun i er ->
        check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee er (List.nth es i))
  | A.EApp (A.EVar { A.txt = g; A.span = gsp }, args, _) ->
    let label = g ^ "(…)" in
    (* A component entry stands in for the call under a name no program can
       spell, so the comparison reads like a variable's. *)
    let against (er : entry) (have : entry option) : bool =
      match have with
      | Some entry ->
        check_elements ~root errctx defs ctx path lets sc re cb ((label, entry) :: ce) ~span ~callee er
          (A.EVar { A.txt = label; A.span = gsp })
      | None ->
        record_elem_skip errctx ~span:(arg_span span t) ~callee ~predicate:(first_slot_pred er.slots)
          ~what:(Printf.sprintf "this component of `%s` is not known to satisfy it" label);
        false
    in
    (match tuple_self_hyp ctx cb g args n with
     | Some h -> each (fun i er -> against er (Option.join (List.nth_opt h i)))
     | None ->
       let declared =
         lazy (match declared_tuple_return ~args ctx cb g with Some d when List.length d = n -> Some d | _ -> None)
       in
       each (fun i er ->
           match
             abstract_flow_any ~component:i ~root defs ctx path lets sc re cb ce ~span:(arg_span span t) ~callee er g
               args
           with
           | Some v ->
             record_abstract_verdict errctx ~span:(arg_span span t) ~callee ~predicate:(first_slot_pred er.slots) v
           | None ->
             (match Lazy.force declared with
              | Some d -> against er (Option.join (List.nth_opt d i))
              | None ->
                record_elem_skip errctx ~span:(arg_span span t) ~callee ~predicate:(first_slot_pred er.slots)
                  ~what:(Printf.sprintf "`%s` declares no proved tuple element return" g);
                false)))
  | _ -> untraced "the tuple's components are not traced here"

(* A tail against a function's element return, whichever shape it has. *)
let check_ret_shape ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (er : ret_elems) (t : A.expr) : bool =
  match er with
  | Single er -> check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee er t
  | Tuple comps -> check_ret_elems ~root errctx defs ctx path lets sc re cb ce ~span ~callee comps t

(* The sort marker of a container argument's ELEMENTS, from the typechecker's
   span table ([None] marker = Int): [Some m] when known, [None] when the
   table is absent or the element type has no SMT sort here (a type variable,
   a record, a tuple). *)
(* [~erased_for]: leftovers design §3.3.  Inside a definition that declares
   abstract refinements, an argument whose elements are an unresolved type
   variable (`Cons(h, acc)` with `acc : List(a)`) gets the ERASED sort (Int,
   marker [None]) when the predicate it is checked against applies one of
   that definition's own abstract refinements: that is the sort
   [Refine_scope.abstract_tyvar_slot] gives the very same elements, so the
   obligation and the elements' facts agree.  Anything else keeps the decline
   (probe q09b: never default a sort at a call site). *)
let elem_marker_of_arg ?(erased_for : A.expr option) (a : A.expr) : string option option =
  match !call_type_map with
  | None -> None
  | Some tm ->
    let module T = March_typecheck.Typecheck in
    let rec strip t = match T.repr t with T.TLin (_, b) -> strip b | t -> t in
    let erased_ok () =
      !current_abstracts <> []
      && (match erased_for with
          | Some pred ->
            List.exists (fun (n, _, _) -> List.mem n !current_abstracts) (Refine_abstract.applications_n pred)
          | None -> false)
    in
    (match Option.map strip (Hashtbl.find_opt tm (T.span_of_expr a)) with
     | Some (T.TCon (_, [ e ])) ->
       (match sort_of_tc_ty e with
        | Some Smt.SInt -> Some None
        | Some Smt.SBool -> Some (Some bool_sort)
        | Some Smt.SFloat -> Some (Some float_sort)
        | Some (Smt.SData (n, _)) -> Some (Some n)
        | _ ->
          (match strip e with
           | T.TVar { contents = T.Unbound _ } when erased_ok () -> Some None
           | _ -> None))
     | _ -> None)

(* §3.5: a parameter whose element slot applies one of the callee's abstract
   refinements (`xs : List({a | p(_)})`) obliges the caller's container to
   satisfy the predicate [p] is instantiated to at this call.  [Some (Ok
   entry)]: the demand, ready for [check_elements] (ordinary element
   subtyping, as for a declared `List({Int | …})`); [Some (Error why)]: [p]
   could not be instantiated here; [None]: not such a slot. *)
let abstract_param_entry ~root (ctx : rctx) defs path sc re (cb : cbenv) (lets : launder) ~(span : A.span)
    (g : string) (t : A.ty) (args : A.expr list) (a : A.expr)
  : (entry, string) result option =
  match abstract_slot_of_ty ~abs:(callee_abstracts ctx g) t with
  | None -> None
  (* A slot that applies one of the callee's abstract refinements in a shape
     not read here is a recorded skip, never a fall-through: read through
     [elem_refinement] by a caller declaring a refinement of the same name,
     it would mean the caller's predicate (§3.4). *)
  | Some (Error why) -> Some (Error (Printf.sprintf "the parameter's element slot is not read here: %s" why))
  | Some (Ok sl) ->
    let p = sl.sl_abs and c = sl.sl_container in
    (match Option.bind (resolve_key ctx g) (Hashtbl.find_opt fn_defs_tbl) with
     | None -> None
     | Some (_, fd) ->
       (* A concrete base states the elements' sort; a type variable's is the
          ARGUMENT's (or, §3.3, the erased one). *)
       let marker ?erased_for () =
         match sl.sl_base with `Concrete s -> Some s | `Tyvar -> elem_marker_of_arg ?erased_for a
       in
       Some
         (let discharge ~y ~fact goal =
            (* An unknown element sort discharges nothing (and the demand
               below declines for the same reason).  The §3.3 erased sort is
               not used here: it depends on the reading being discharged. *)
            match marker () with
            | Some m -> scratch_implies ~root defs ctx path lets sc re cb ~span ~callee:g m ~y ~fact goal
            | None -> false
          in
          Result.bind
            (instantiate_abstract ~stable:(stable_local ctx) ~named:(named_predicate_n (callee_sig ctx defs cb))
               ~local_lambda:(local_lambda_of lets) ~discharge fd p args) (fun (y, q) ->
              let body = instantiate_slot sl (y, q) in
              (* The demand's element sort is the ARGUMENT's: unlike a result
                 demand, nothing declared states it.  Defaulting to Int made a
                 correct `List(String)` call a false violation (probe q09b,
                 2026-10-07), so an unknown sort declines instead. *)
              match marker ~erased_for:body () with
              | Some m ->
                (* A by-name callback's reading is over `$cb_arg`; name the
                   element `_` instead, so a diagnostic reads `p(_)`. *)
                let y, body =
                  if String.length y > 0 && y.[0] = '$' then
                    ("_", subst_params [ (y, A.EVar { A.txt = "_"; A.span = A.dummy_span }) ] body)
                  else (y, body)
                in
                Ok (entry_of_slots c [ Some (Refined (y, body, m)) ])
              | None ->
                Error
                  (Printf.sprintf
                     "the element type of the argument passed for `%s`'s parameter is not known here" p))))

(* Whether every container-return tail [visit_fn] checked in its most recent
   call was PROVED ([check_elements]' own verdict), and every element
   obligation at a SELF-call's arguments too ([check_arg_elements]);
   [gate_elem_returns] reads it straight after a scratch walk. *)
let last_elem_return_proved : bool ref = ref false

(* The LOCAL `fn` being walked with a declared container return, and its own
   verdict cell ([visit_local_fn], design 2026-10-18 element-flow follow-ups,
   phase 3): a call reaching exactly that signature through [cbenv] is a
   self-call of the local, and an unproved element argument there clears the
   LOCAL's verdict (the induction gate below), never the enclosing
   function's — whose own self-calls inside the local keep clearing
   [last_elem_return_proved]. *)
let local_elem_self : (fn_sig * bool ref) option ref = ref None

(* The element obligations a call's arguments owe the callee's declared
   parameter types.  An abstract slot is tried FIRST: read through
   [elem_refinement] by a caller that declares an abstract refinement of the
   same name, it would mean the caller's predicate, not the callee's. *)
let check_arg_elements ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (sg : fn_sig) (args : A.expr list) : unit =
  (* A call to the function being walked: its result is trusted through the
     structural induction hypothesis ([elem_ret_hyp]) only while the
     recursive call's own element preconditions hold.  An argument slot that
     is not PROVED (a skip as much as a violation) breaks the induction, so
     the function's element return is not proved ([gate_elem_returns]).
     Review of 0ddfcda45: `go_b(t, pred, Cons(h, acc))` with no `pred(h)`
     test skipped its `acc : List(a[p])` slot, yet the hypothesis made
     `go_b`'s return proved and every caller's demand with it; the same held
     for a concrete slot (`acc : List({Int | _ > 0})`) since before
     abstract refinements. *)
  let self_call =
    match !enclosing_fn with
    | Some fd ->
      fd.A.fn_name.A.txt = callee
      && (not (List.mem callee ctx.locals))
      && not (List.mem_assoc callee cb)
    | None -> false
  in
  let local_self =
    match !local_elem_self, List.assoc_opt callee cb with
    | Some (lsg, cell), Some s when s == lsg -> Some cell
    | _ -> None
  in
  let note ok =
    if not ok then begin
      if self_call then last_elem_return_proved := false;
      Option.iter (fun cell -> cell := false) local_self
    end
  in
  List.iteri
    (fun i a ->
      match List.nth_opt sg.param_tys i with
      | Some t ->
        (match
           Option.bind t (fun t ->
               match abstract_param_entry_n ctx defs cb lets callee t args a with
               | Some (Ok er) -> Some (Ok er)
               | Some (Error (shown, why)) -> Some (Error (shown, why))
               | None ->
                 Option.map (Result.map_error (fun why -> ("p(_)", why)))
                   (abstract_param_entry ~root ctx defs path sc re cb lets ~span:(arg_span span a) callee t args a))
         with
         | Some (Ok er) ->
           note (check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee er a)
         | Some (Error (shown, why)) ->
           note
             (record_abstract_verdict errctx ~span:(arg_span span a) ~callee
                ~predicate:shown (`Uninstantiated why))
         | None ->
           (* The slot names the CALLEE's parameters: read at this call's
              actuals, never in the caller's namespace (design 2026-10-18
              element-flow follow-ups, rows z1-z1''': `need_lt(ys, 10)` was
              proved against the caller's `let n = 1000`). *)
           (match elem_refinement t with
            | Some er ->
              (match instantiate_entry ~mode:`Any ~formals:sg.param_names ~args er with
               | Ok er -> note (check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee er a)
               | Error why ->
                 let pname = Option.value ~default:"_" (List.nth_opt sg.param_names i) in
                 record_elem_skip errctx ~span:(arg_span span a) ~callee
                   ~predicate:(first_slot_pred er.slots)
                   ~what:(Printf.sprintf "the parameter `%s` cannot be read at this call: %s" pname why);
                 note false)
            | None -> ()))
      | None -> ())
    args

(* …and the element obligations of a construction's container-typed FIELDS
   (`type T = { xs : List({Int | p}) }`), the companion of
   [check_ctor_fields]: [only] restricts to the updated fields of a
   `{ r with … }`, exactly as there. *)
let check_field_elements ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv) (ce : contenv)
    ~(span : A.span) ~(callee : string) (sg : fn_sig) (fields : (string * A.expr) list)
    ~(only : string list option) : unit =
  List.iteri
    (fun i pn ->
      if (match only with None -> true | Some us -> List.mem pn us) then
        match List.nth_opt sg.param_tys i, List.assoc_opt pn fields with
        | Some t, Some e ->
          (match elem_refinement t with
           (* A slot naming a sibling FIELD (`xs : List({Int | _ < n})`) has
              no formal/actual pairing here, and read in the constructing
              scope it would mean the caller's `n`: a recorded skip, never
              read (design 2026-10-18 element-flow follow-ups §1.2). *)
           | Some er when not (entry_is_closed er) ->
             let what =
               (* A variant's positional `$i` has no sibling field to name:
                  the free name is simply unbound in the constructor. *)
               if String.length pn > 0 && pn.[0] = '$' then
                 Printf.sprintf "the element refinement of argument %s of the constructor names a variable it does not bind"
                   (String.sub pn 1 (String.length pn - 1))
               else Printf.sprintf "the element refinement of field `%s` names another field" pn
             in
             record_elem_skip errctx ~span:(arg_span span e) ~callee
               ~predicate:(first_slot_pred er.slots) ~what
           | Some er ->
             ignore (check_elements ~root errctx defs ctx path lets sc re cb ce ~span ~callee er e)
           | None -> ())
        | _ -> ())
    sg.param_names

(* ── Container codomains at the pass site (2026-09-18 plan, Phase 2) ───────
   A callable passed where `(… ) -> List({Int | p})` is expected owes the
   element refinement on everything it returns — the container counterpart of
   [check_pass_sites]' scalar codomain arm, and what makes the codomain safe
   to assume through the callback parameter ([declared_elem_return]):

   - an inline lambda: each tail of its body, as a return tail, with the
     lambda's parameters shadowing the caller's names;
   - a named callable: its own element return (proved declared return, or a
     callback parameter's codomain) must imply the expected one, slot by slot;
   - anything else: a recorded skip. *)
let check_pass_site_elements ~root errctx defs (ctx : rctx) path lets sc re (cb : cbenv)
    (ce : contenv) ~(span : A.span) (callee_sg : fn_sig) (args : A.expr list) : unit =
  List.iteri
    (fun i a ->
      match List.nth_opt callee_sg.param_tys i with
      | Some (Some (A.TyArrow (_, cod))) ->
        (match elem_refinement (Some cod) with
         | None -> ()
         (* An expected codomain naming a parameter (the callee's, or the
            domain's binder) has no single meaning at this pass site: read in
            the caller's namespace it named the caller's variable.  A
            recorded skip (design 2026-10-18 element-flow follow-ups §1.2). *)
         | Some er when not (entry_is_closed er) ->
           record_elem_skip errctx ~span:(arg_span span a) ~callee:"<callable>"
             ~predicate:(first_slot_pred er.slots)
             ~what:"the expected codomain's element refinement names a parameter, which has no single meaning at the pass site"
         | Some er ->
           (match a with
            | A.ELam (ps, body, lsp) ->
              let names = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
              let ctx' = local_shadow ~spans:(param_spans ps) ctx names in
              let sc' = scope_shadow sc names in
              let cb' = List.fold_left cb_add_param (cb_shadow cb names) ps in
              let ce' = cont_add_params ce ps in
              List.iter
                (fun (p, t, bound) ->
                  match lambda_tail_rebinds bound t with
                  | Some n ->
                    record_elem_skip errctx ~span:(arg_span lsp t) ~callee:"return of <lambda>"
                      ~predicate:(first_slot_pred er.slots)
                      ~what:
                        (Printf.sprintf
                           "the lambda's return expression mentions `%s`, bound inside the lambda" n)
                  | None ->
                    let p = rename_path bound p in
                    ignore
                      (check_elements ~root errctx defs ctx' p (launder_shadow lets names) sc' re cb' ce'
                         ~span:lsp ~callee:"return of <lambda>" er t))
                (tails_bound (path_shadow path names) [] body)
            | A.EVar { A.txt = g; A.span = gsp } ->
              (* The callable's element return stands in for its result under
                 its own name, so the implication reads like a variable's. *)
              (match declared_elem_return ctx cb g with
               | Some e ->
                 let ce' = (g, e) :: cont_shadow ce [ g ] in
                 ignore
                   (check_elements ~root errctx defs ctx path lets sc re cb ce' ~span:gsp
                      ~callee:(Printf.sprintf "return of %s" g) er a)
               | None ->
                 record_elem_skip errctx ~span:gsp ~callee:g ~predicate:(first_slot_pred er.slots)
                   ~what:(Printf.sprintf "`%s` declares no proved element return to imply the expected codomain from" g))
            | _ ->
              record_elem_skip errctx ~span ~callee:"<callable>" ~predicate:(first_slot_pred er.slots)
                ~what:"the passed callable is neither a named function, a callback parameter, nor an inline lambda"))
      | _ -> ())
    args

(* Is this an admitted right-hand side for a `let` path fact — a flat
   `let n = e`, or either arm of `let n = if g do a else b end`?

   [let_equality_rhs] excludes a BARE VARIABLE for a documented reason: the
   path translator reflects a variable at the INTEGER sort, so aliasing an
   ADT-typed name (`let u = o` with `o : Option(Int)`) mixes sorts in one VC
   and the sort-conflict gate drops the WHOLE VC — unrelated obligations
   included.  An `Int` alias mixes nothing, though (`let b = a`, or the arm
   in `if c < 1 do 1 else c end`), so admit one only when the typechecker's
   span table says the binder really is `Int`.

   No table (most unit fixtures) and no recorded binding span both answer
   "not admitted": conservative in the direction that costs a proof rather
   than soundness.  [Refine_check.check_module]'s production path always
   passes the table, so this is a test-harness distinction, not a user-facing
   one — assert on it with [has_refine_error_typed]. *)
let let_rhs_admitted (ctx : rctx) (e : A.expr) : bool =
  match e with
  | A.EVar { A.txt = v; _ } ->
    (match List.assoc_opt v ctx.binds with
     | Some sp -> caller_sort_at sp = Some Smt.SInt
     | None -> false)
  | _ -> let_equality_rhs e

(* A binding of [names] that leaves them UNPINNED (a lambda's or local
   `fn`'s parameter, a `let?` binder): tag them, and every name whose
   defining fact the rebinding retires, as opaque (re-review of fece9d212;
   see [opaque_name_marker]).  Returns the path to continue with, already
   [path_shadow]ed. *)
let rebind_opaque (path : (A.expr * bool) list) (lets : launder) (sc : scope) (names : string list)
  : (A.expr * bool) list =
  let untied =
    untied_by_rebinding path names
    @ List.filter_map
        (fun (k, rhs) -> if (not (List.mem k names)) && expr_mentions names rhs then Some k else None)
        lets
    @ List.filter_map
        (fun (k, (_, q, _)) -> if (not (List.mem k names)) && expr_mentions names q then Some k else None)
        sc
  in
  tag_opaque (path_shadow path names) (untied @ names)

(* The container-return demand of the function whose body [visit] is walking
   (2026-09-18 plan, Phase 1): its callee label, element entry, clause span,
   and the TAIL expressions not yet checked, identified physically.  [visit]
   checks a tail against the entry when it reaches it, with the scope, path
   and container env AT that point, so a tail naming a block-local `let` sees
   the facts that `let` established.  Suspended ([None]) inside every nested
   lambda / local `fn`, which have returns of their own; [visit_fn] checks any
   tail the walk never reached with the parameter-only env, as before.  The
   last component is the verdict cell a failing tail clears:
   [last_elem_return_proved] for a top-level function, the local's own cell
   for a block-level `fn` ([visit_local_fn]), so a local's tails never touch
   the enclosing function's verdict (design 2026-10-18 element-flow
   follow-ups, G3-2). *)
let ret_elem_demand :
    (string * ret_elems * A.span * A.expr list ref * bool ref) option ref =
  ref None

let with_no_ret_demand (f : unit -> 'a) : 'a =
  let saved = !ret_elem_demand in
  ret_elem_demand := None;
  Fun.protect ~finally:(fun () -> ret_elem_demand := saved) f

(* The tails of one clause [body] of [fname], which declares the container
   return [er], for [ret_elem_demand] and the leftover check: each as
   [(path, tail, (renamed path, renamed tail, complete))].  A tail reached
   under an inner binding that REBINDS a name the entry mentions (`let n =
   100` before `[50]` in a function returning `List({Int | _ < n})`) is not
   about the declared parameter: checked there, `_ < n` meant the local and
   proved `below(10) = [50]`.  A recorded skip, never checked, and [verdict]
   is cleared — the scalar post engine's rule
   ([Refine_post.check_post_induction]'s [check_tails]); design 2026-10-18
   element-flow follow-ups, row z2.  For the fallback check, which runs in the
   parameters' env, inner binders clashing with a parameter ([pnames]) are
   renamed apart in the path and the tail ([Refine_post.rename_free]). *)
(* The predicate a skip about a container return names: the first slot of
   its first entry (a [Tuple] has at least one). *)
let ret_elems_pred (er : ret_elems) : string =
  match er with
  | Single e -> first_slot_pred e.slots
  | Tuple cs ->
    (match List.find_map Fun.id cs with
     | Some e -> first_slot_pred e.slots
     | None -> "<element refinement>")

let elem_return_tails errctx ~(label : string) ~(fname : string) ~(span : A.span)
    ~(verdict : bool ref) ~(pnames : string list) (base : (A.expr * bool) list) (body : A.expr)
    (er : ret_elems) =
  List.filter_map
    (fun (p, t, bound) ->
      (* Every component of a tuple return counts (leftovers phase C). *)
      match
        List.find_opt (fun n -> List.exists (elem_entry_mentions [ n ]) (ret_entries er)) bound
      with
      | Some n ->
        record_elem_skip errctx ~span:(arg_span span t) ~callee:label
          ~predicate:(ret_elems_pred er)
          ~what:
            (Printf.sprintf "the return expression of `%s` under an inner binding that rebinds `%s`"
               fname n);
        verdict := false;
        None
      | None ->
        let clash = List.filter (fun n -> List.mem n pnames) bound in
        let env = List.map (fun n -> (n, inner_name n)) (List.sort_uniq compare clash) in
        let t', complete = rename_free_checked env t in
        Some (p, t, (rename_path clash p, t', complete)))
    (tails_bound base [] body)

(* The tails of [ts] the walk never reached ([remaining]), checked under the
   env given (the leftover check of [elem_return_tails]'s doc). *)
let check_leftover_tails ~root errctx defs ctx lets sc re cb ce ~(label : string) ~(fname : string)
    ~(span : A.span) ~(verdict : bool ref) (er : ret_elems) ts (remaining : A.expr list ref) : unit =
  List.iter
    (fun (_, t, (p', t', complete)) ->
      if List.exists (fun r -> r == t) !remaining then
        if not complete then begin
          (* An inner binder the renaming could not reach is still under the
             parameter's name: not checked. *)
          record_elem_skip errctx ~span:(arg_span span t) ~callee:label
            ~predicate:(ret_elems_pred er)
            ~what:
              (Printf.sprintf
                 "the return expression of `%s` under an inner binding of a parameter's name" fname);
          verdict := false
        end
        else if not (check_ret_shape ~root errctx defs ctx p' lets sc re cb ce ~span ~callee:label er t')
        then verdict := false)
    ts

(* Termination obligations (termination design §3.4, phase 2), by the span
   of the recursive call they belong to: [check_module] fills it from
   [Refine_term.plan_metrics] before the walk, and [visit] discharges each one
   when it reaches that call, with the path and scope facts that reach it.
   The verdicts are collected per span ([term_verdicts]: a call the walk
   visits twice must prove both times).  Empty outside [check_module]'s walk. *)
let term_sites : (A.span, Refine_term.metric_site) Hashtbl.t ref = ref (Hashtbl.create 1)

let term_verdicts : (A.span, Obligation.verdict list) Hashtbl.t = Hashtbl.create 16

type report_metrics = {
  sites : (A.span, Refine_term.metric_site) Hashtbl.t;
  mutable needs_recheck : bool;
}

let report_metrics : report_metrics option ref = ref None

let check_report_metric report (cx : call_ctx) ~span ~callee (site : Refine_term.metric_site) =
  let module RS = Reflect_state in
  let module Solver = March_refine.Solver in
  let save cell = let value = !cell in fun () -> cell := value in
  (* Use the facts at this call, but keep the probe's ledger, fresh names and
     solver health separate from the program's checks. Stage 2 can change the
     reflection frontier, so leave metrics that need it to the report recheck. *)
  if !RS.arm_on then begin
    report.needs_recheck <- true;
    None
  end else begin
    let restore = Reflect_stage.snapshot () in
    let restore_state =
      [ save RS.frontier_seen; save RS.links; save scope_fact_dropped;
        save Refine.shared_solver; save Refine.solver_failure; save Refine.queried;
        save Refine.consecutive_hangs; save Refine.queries_asked; save Refine.queries_unanswered;
        save Refine.last_core; save Refine.last_assumed;
        save Solver.malformed_count; save Solver.malformed_messages ]
    in
    let uses = Hashtbl.copy Obligation.uses_tbl in
    let unanswered = !Refine.queries_unanswered and malformed = !Solver.malformed_count in
    let out = ref None in
    Refine.shared_solver := None;
    RS.frontier_seen := false;
    Fun.protect ~finally:(fun () ->
      Refine.shutdown ();
      List.iter (fun f -> f ()) restore_state;
      restore ();
      Hashtbl.reset Obligation.uses_tbl;
      Hashtbl.iter (Hashtbl.replace Obligation.uses_tbl) uses)
      (fun () ->
        Obligation.with_scratch (fun () ->
          check_call_stage { cx with errctx = Err.create () } ~span ~callee
            ~subject:Decreases ~kind:Obligation.Termination ~verdict_out:out
            site.Refine_term.ms_sig site.Refine_term.ms_args site.Refine_term.ms_rp);
        if (!RS.frontier_seen && (!Reflect_stage.disable_stage1 || !out <> Some Obligation.Proved))
           || !Refine.queries_unanswered <> unanswered || !Solver.malformed_count <> malformed
        then report.needs_recheck <- true;
        !out)
  end

(* Termination phase 3, rule (a): the call spans whose induction hypothesis
   is under consideration ([ih_watch]), and those the scratch walk of
   [ih_prepare] actually reached ([ih_reached]).  A call the walk never
   visits (an arm guard) has no checked precondition, so it gets no IH. *)
let ih_watch : (A.span, unit) Hashtbl.t = Hashtbl.create 16

let ih_reached : (A.span, unit) Hashtbl.t = Hashtbl.create 16

(* Set only for [ih_prepare]'s scratch walk, which needs the CALL
   obligations (termination and preconditions) and nothing else: no
   function's or local's return is checked, and no local is lent a return
   (one fewer fact can only lose a precondition proof, never make one). *)
let calls_only_walk : bool ref = ref false

(* ── Lemma bodies (reflection design §4.3) ──────────────────────────────
   A lemma's theorem [P] is a goal at every tail of its body, checked under
   the facts the walk has there: the match arm, the lemma calls before it and
   the `assert`s that were proved.  [lemma_walk] is set while [visit_fn] walks
   a valid lemma; [visit] checks a tail when it has walked it, so a tail that
   is itself a lemma call contributes that call's fact. *)
type proof_goal = Theorem | Return_value | Return_fact

type lemma_walk = {
  lw_name : string;
  lw_sig : fn_sig;  (** "$t" :: the parameters; one refined parameter, [P] *)
  lw_args : A.expr list;
  mutable lw_tails : A.expr list;  (** not walked yet (physical identity) *)
  mutable lw_verdicts : Obligation.verdict list;
  lw_goal : proof_goal;
}

let lemma_walk : lemma_walk option ref = ref None

(* The function whose result contract [post_scratch_verdict] is walking (its
   name's span), and whether every tail proved. *)
let post_walk_span : A.span option ref = ref None
let post_walk_ok = ref false

(* Walking a valid lemma's body, theorem or not: [ih_prepare]'s calls-only walk
   checks a recursive lemma call's preconditions with no [lemma_walk], and
   those need the same match-arm selector links (§4.3) the theorem walk has,
   or a hypothesis like `okz(g)` never reaches `okz(k)` and the induction
   hypothesis is withheld. *)
let lemma_body : bool ref = ref false

(* `ghost fn` names of the module being checked (lib/desugar/ghost.ml).  A
   match arm whose scope holds a hypothesis about one gets the lemma body's
   pattern links (§4.3): a ghost specification is about structure the
   program never computes, and those links are what let the checker unfold
   it at the matched constructor.  Gated, like the quantified case, so a
   program without ghost code sends the solver exactly what it did before. *)
let ghost_fn_names : (string, unit) Hashtbl.t = Hashtbl.create 8

let rec mentions_ghost_fn (e : A.expr) : bool =
  match e with
  | A.EApp (f, args, _) ->
    (match f with
     | A.EVar { A.txt; _ } -> Hashtbl.mem ghost_fn_names (March_desugar.Lemma_erase.last_segment txt)
     | _ -> false)
    || mentions_ghost_fn f || List.exists mentions_ghost_fn args
  | A.ELam (_, b, _) | A.EAnnot (b, _, _) | A.ERefineMsg (b, _, _) | A.EField (b, _, _) -> mentions_ghost_fn b
  | A.EIf (c, a, b, _) -> mentions_ghost_fn c || mentions_ghost_fn a || mentions_ghost_fn b
  | A.ETuple (es, _) | A.ECon (_, es, _) -> List.exists mentions_ghost_fn es
  | _ -> false
let proof_depth = ref 0
let proof_assertions : (A.span, bool) Hashtbl.t = Hashtbl.create 16
let proof_results : (A.span, (A.expr * bool) list) Hashtbl.t = Hashtbl.create 16

let in_static_proof () =
  !proof_depth > 0
  || (match !lemma_walk with Some lw -> lw.lw_goal = Theorem | None -> false)

let with_assert_proof f =
  let saved_depth = !proof_depth and saved_walk = !lemma_walk and saved_body = !lemma_body in
  Fun.protect ~finally:(fun () ->
    proof_depth := saved_depth;
    lemma_walk := saved_walk;
    lemma_body := saved_body) @@ fun () ->
  proof_depth := saved_depth + 1;
  lemma_walk := None;
  lemma_body := true;
  f ()

(* Speculative walks must not publish proof facts into their caller's walk. *)
let with_proof_scratch f =
  let facts = Hashtbl.copy proof_results and assertions = Hashtbl.copy proof_assertions in
  let depth = !proof_depth in
  Fun.protect ~finally:(fun () ->
    Hashtbl.reset proof_results;
    Hashtbl.iter (Hashtbl.replace proof_results) facts;
    Hashtbl.reset proof_assertions;
    Hashtbl.iter (Hashtbl.replace proof_assertions) assertions;
    proof_depth := depth) f


(** Lemmas that passed L1-L3 and L5 in this module, by declaring span. *)
let lemma_valid : (A.span, unit) Hashtbl.t = Hashtbl.create 16

(** Well-formed lemmas whose theorem the completed proof gate did not admit. *)
let lemma_unadmitted : (A.span, unit) Hashtbl.t = Hashtbl.create 16

(* ── The stdlib lemma manifest (reflection design §10 phase 3, I10) ──────
   `stdlib/lemmas.verified` lists each shipped lemma that proved, with a
   digest of the text of every file its theorem and proof reach.  A stdlib
   lemma whose entry still matches is admitted without re-proving it, so a
   user program does not pay for the stdlib's proofs on every check.  Any
   edit to a file it reaches changes the digest, and the lemma is proved
   again; a test regenerates the manifest and fails when it is stale. *)

(** Lemmas the manifest admitted in this module, by declaring span. *)
let lemma_manifest_ok : (A.span, unit) Hashtbl.t = Hashtbl.create 16

(** Each lemma's manifest digest in this module, by declaring span. *)
let lemma_digest : (A.span, string) Hashtbl.t = Hashtbl.create 16

(** Set by `--emit-lemma-manifest`: prove every lemma, admit none from the
    manifest. *)
let manifest_off = ref false

(** The stdlib lemmas this run has to prove itself: those whose digest the
    manifest does not hold (every one when the manifest is being written, the
    lemmas of an edited stdlib file otherwise). *)
let lemma_unvouched : (A.span, unit) Hashtbl.t = Hashtbl.create 16

let manifest_name = "lemmas.verified"

(** The stdlib lemmas the last module admitted, with their digests: the
    manifest `--emit-lemma-manifest` prints. *)
let manifest_rows : (string * string) list ref = ref []

let read_manifest (path : string) : (string * string) list =
  match In_channel.with_open_bin path In_channel.input_all with
  | text ->
    String.split_on_char '\n' text
    |> List.filter_map (fun l ->
           match String.split_on_char '\t' l with
           | [ q; d ] when q <> "" && q.[0] <> '#' -> Some (q, d)
           | _ -> None)
  | exception Sys_error _ -> []

(* A parameter type of the program function [f] whose short name is
   conflated with another declaration ([Refine_encode.conflated_declarants]):
   the type and the modules declaring it. *)
let conflated_param_type ?decl_span (f : string) : (string * string list) option =
  match !Witness.current_module with
  | None -> None
  | Some m ->
    (* The declaration the predicate's name denotes: the one in scope where
       the predicate is written ([decl_span]), else a user file's, else any.
       The first bare-name match was a stdlib `fn size` (`Deque.size`, …),
       so a user's `size` over a conflated type never got this message. *)
    let rec find ok ds =
      List.find_map
        (function
          | A.DFn (fd, _) when fd.A.fn_name.A.txt = f && ok fd -> Some fd
          | A.DMod (_, _, inner, _) -> find ok inner
          | _ -> None)
        ds
    in
    let find ds =
      let user (fd : A.fn_def) = not (March_typecheck.Typecheck_builtins.file_is_stdlib fd.A.fn_name.A.span.A.file) in
      let in_scope (fd : A.fn_def) = Some fd.A.fn_name.A.span = decl_span in
      match (if decl_span = None then None else find in_scope ds) with
      | Some fd -> Some fd
      | None -> ( match find user ds with Some fd -> Some fd | None -> find (fun _ -> true) ds)
    in
    let rec tys (t : A.ty) : string list =
      match t with
      | A.TyCon (n, args) -> Refine_encode.written_type_name n :: List.concat_map tys args
      | A.TyRefine (b, _, _) | A.TyLinear (_, b) -> tys b
      | A.TyTuple ts -> List.concat_map tys ts
      | _ -> []
    in
    Option.bind (find m.A.mod_decls) (fun (fd : A.fn_def) ->
        let names =
          List.concat_map
            (fun (c : A.fn_clause) ->
              List.concat_map
                (function A.FPNamed p | A.FPDefault (p, _) -> Option.fold ~none:[] ~some:tys p.A.param_ty | A.FPPat _ -> [])
                c.A.fc_params)
            fd.A.fn_clauses
        in
        List.find_map
          (fun n ->
            match Refine_encode.conflated_declarants n with
            | [] -> None
            | paths -> Some (n, paths))
          names)

let is_lemma (fd : A.fn_def) = List.mem "lemma" fd.A.fn_attrs

(** Every call of a lemma in this module, by call span: the lemma it reaches,
    by the termination graph's resolved identity (the rule erasure and
    reflection share), and that lemma's declared theorem. *)
let lemma_call_sites : (A.span, A.fn_def) Hashtbl.t = Hashtbl.create 16

(** The lemma calls whose fact the emitting walk added (§4.4), for the LSP. *)
let lemma_fact_spans : (A.span, unit) Hashtbl.t = Hashtbl.create 16

(* The call a block statement makes, when it is `l(..)` or `let _ = l(..)`. *)
let stmt_call (e : A.expr) : A.expr option =
  match e with
  | A.EApp (A.EVar _, _, _) -> Some e
  | A.ELet ({ A.bind_pat = A.PatWild _; bind_expr = A.EApp (A.EVar _, _, _) as c; _ }, _) -> Some c
  | _ -> None

(* An input-only universal postcondition is a fact about the actuals even
   when the returned value is never read by the next contract. Use stable
   actuals so the instantiated fact cannot re-evaluate an argument. *)
let quantified_call_fact ctx defs = function
  | A.EApp (A.EVar f, args, sp)
    when List.for_all (function A.EVar _ | A.ELit _ -> true | _ -> false) args
         && not (Hashtbl.mem lemma_call_sites sp) ->
    (match resolve_call_arity ctx defs f.A.txt (List.length args) with
     | Some (Some sg) ->
       (match sg.ret with
        | Some (b, p) when input_only_forall b p ->
          Option.map (fun (_, pred, _) -> (pred, sp, List.length sg.refined)) (instantiate_ret sg args)
        | _ -> None)
     | _ -> None)
  | _ -> None

let checked_call_fact checkpoint = function
  | None -> []
  | Some (pred, span, required) ->
    let obligations = Obligation.since checkpoint in
    let preconditions = List.filter (fun (o : Obligation.t) ->
      o.span = span && o.kind = Obligation.Precondition) obligations in
    if List.length preconditions >= required
       && List.for_all (fun (o : Obligation.t) -> o.verdict = Obligation.Proved) obligations
    then [(pred, false)]
    else []

let rec lemma_tails goal (e : A.expr) : A.expr list =
  let tails = lemma_tails goal in
  let block es = match List.rev es with last :: _ -> tails last | [] -> [e] in
  match e with
  | A.EBlock (es, _) -> block es
  (* Check the theorem before the block's fuel and path facts go out of scope. *)
  | A.EProof (A.PWithFuel (_, _, es), _) when goal = Theorem -> block es
  | A.EIf (_, a, b, _) -> tails a @ tails b
  | A.EMatch (_, brs, _) -> List.concat_map (fun (br : A.branch) -> tails br.A.branch_body) brs
  | _ -> [ e ]

(* Check a scoped goal at each normal exit of its hint body, retaining the
   branch's facts. Like a lemma's tails, only the last statement branches;
   earlier statements are walked normally in their lexical scope. *)
let rec proof_body (goal : A.expr) (span : A.span) (hints : A.expr) : A.expr =
  let finish = proof_body goal span in
  match hints with
  | A.EBlock (es, sp) ->
    (match List.rev es with
     | [] -> A.EAssert (goal, span)
     | last :: rest -> A.EBlock (List.rev_append rest [finish last], sp))
  | A.EIf (c, t, f, sp) -> A.EIf (c, finish t, finish f, sp)
  | A.EProof (A.PWithFuel (f, n, body), sp) ->
    A.EProof (A.PWithFuel (f, n, [finish (A.EBlock (body, sp))]), sp)
  | A.EMatch (e, brs, sp) ->
    A.EMatch (e, List.map (fun (b : A.branch) -> { b with branch_body = finish b.branch_body }) brs, sp)
  | e -> A.EBlock ([e; A.EAssert (goal, span)], span)

(* Only bindings in scope at the assertions synthesized by [proof_body]
   can change what a free name in the goal denotes. A nested proof used
   as a hint keeps its own binders even if it is the final hint. *)
let rec proof_exit_binders hints =
  let statement = function
    | A.ELet (b, _) -> pat_binders b.A.bind_pat
    | A.ELetFn (n, _, _, _, _) -> [n.A.txt]
    | _ -> []
  in
  match hints with
  | A.EBlock (es, _) | A.EProof (A.PWithFuel (_, _, es), _) ->
    (match List.rev es with
     | [] -> []
     | last :: rest -> proof_exit_binders last @ List.concat_map statement rest)
  | A.EIf (_, t, f, _) -> proof_exit_binders t @ proof_exit_binders f
  | A.EMatch (_, branches, _) ->
    List.concat_map (fun (b : A.branch) -> pat_binders b.branch_pat @ proof_exit_binders b.branch_body) branches
  | e -> statement e

(* A goal as a call to a synthetic signature (the [Decreases] device): one
   refined parameter ["$t"], applied to [0], whose predicate is [goal] over the
   formals [names], applied to themselves.  [base] supplies the formals'
   declared types when they are a function's parameters. *)
let goal_sig ?(base : fn_sig option) (names : string list) (goal : A.expr) : fn_sig * A.expr list =
  let n = List.length names in
  let pick f d = match base with Some b when List.length (f b) = n -> f b | _ -> List.init n (fun _ -> d) in
  let rp = { Refine_encode.idx = 0; binder = "$t"; pred = goal; sort = None } in
  ( { param_names = "$t" :: names;
      param_str = false :: pick (fun b -> b.param_str) false;
      param_scalar = March_refine.Smt.SInt :: pick (fun b -> b.param_scalar) March_refine.Smt.SInt;
      param_tys = None :: pick (fun b -> b.param_tys) None;
      refined = [ rp ]; ret = None; ret_sort = None; ret_ty = None },
    A.ELit (A.LitInt 0, A.dummy_span) :: List.map (fun x -> A.EVar { A.txt = x; span = A.dummy_span }) names )

(* A typechecked type as the surface type a signature records, for the
   shapes a goal formal can have; [None] otherwise. *)
let rec surface_of_tc (t : T.ty) : A.ty option =
  let nm txt = { A.txt; span = A.dummy_span } in
  match T.repr t with
  | T.TCon (n, args) ->
    let n = March_typecheck.Typecheck_nominal.refine_name n in
    let args' = List.filter_map surface_of_tc args in
    if List.length args' = List.length args then Some (A.TyCon (nm n, args')) else None
  | T.TVar _ -> Some (A.TyVar (nm "a"))
  | T.TTuple ts ->
    let ts' = List.filter_map surface_of_tc ts in
    if List.length ts' = List.length ts then Some (A.TyTuple ts') else None
  | _ -> None

(* The variables [e] reads: every [EVar] that is not the head of an
   application, in first-seen order, each with the type the typechecker
   recorded at its first occurrence (so a goal declares an element `h` at
   its element sort, not at the `Int` default). *)
let goal_vars_typed (e : A.expr) : (string * A.ty option) list =
  let acc = ref [] in
  let bound = ref [] in
  let add (v : A.name) =
    if not (List.mem v.A.txt !bound) && v.A.txt <> "_" && not (List.mem_assoc v.A.txt !acc) then
      let ty =
        match !Refine_encode.call_type_map with
        | Some tm -> Option.bind (Hashtbl.find_opt tm v.A.span) surface_of_tc
        | None -> None
      in
      acc := (v.A.txt, ty) :: !acc
  in
  let rec go (e : A.expr) =
    match March_ast.Bounded_pred.view e with
    | Some q ->
      List.iter go (March_ast.Bounded_pred.domain_exprs q.domain);
      let saved = !bound in
      bound := q.binder.txt :: saved;
      go q.body;
      bound := saved
    | None -> match e with
    | A.EVar v -> add v
    | A.EApp (A.EVar _, args, _) -> List.iter go args
    | A.EApp (f, args, _) -> go f; List.iter go args
    | A.ECon (_, args, _) | A.ETuple (args, _) -> List.iter go args
    | A.EField (x, _, _) | A.EAnnot (x, _, _) -> go x
    | A.EIf (c, a, b, _) -> go c; go a; go b
    | _ -> ()
  in
  go e;
  List.rev !acc

let rec visit ~root errctx defs (ctx : rctx) (path : (A.expr * bool) list)
    (lets : launder) (sc : scope) (re : recenv) (cb : cbenv) (ce : contenv) (e : A.expr) : unit =
  match !lemma_walk with
  | Some lw when List.memq e lw.lw_tails ->
    lw.lw_tails <- List.filter (fun t -> t != e) lw.lw_tails;
    visit_inner ~root errctx defs ctx path lets sc re cb ce e;
    let cx = cx_of ~root errctx defs ctx (lemma_call_facts ~root errctx defs ctx path lets sc re cb ce e @ path)
        lets sc re cb ce in
    let out = ref None in
    let args = if lw.lw_goal = Return_value then e :: List.tl lw.lw_args else lw.lw_args in
    check_call cx ~span:(T.span_of_expr e) ~callee:lw.lw_name ~subject:Lemma_goal ~kind:Obligation.Postcondition
      ~verdict_out:out lw.lw_sig args (List.hd lw.lw_sig.refined);
    lw.lw_verdicts <- Option.value ~default:(Obligation.Skipped Obligation.Solver_undecided) !out :: lw.lw_verdicts
  | _ -> visit_inner ~root errctx defs ctx path lets sc re cb ce e

(* The fact a statement-position lemma call [e] adds after it, in its own
   block (§4.4): the lemma's theorem at the call's arguments, from the
   induction hypothesis at an eligible span (TERM rule (a) already demands
   the preconditions there), else from the lemma's admitted contract when
   every precondition at this call proved.  [e] has been walked, so its
   precondition obligations are in the ledger.  The checker's resolution of
   the name must reach the very lemma the graph does: its signature carries
   that lemma's theorem (physical identity). *)
and lemma_call_facts ~root errctx defs (ctx : rctx) ?(quiet = false) path lets sc re cb ce (e : A.expr) :
    (A.expr * bool) list =
  ignore (root, path, lets, sc, re, cb, ce);
  match e with
  (* A tail assertion has already run its static check in [visit_inner]. *)
  | A.EAssert (p, sp) when in_static_proof () && Hashtbl.find_opt proof_assertions sp = Some true ->
    [(p, false)]
  | A.EProof ((A.PAssertBy _ | A.PExistsBy _ | A.PCalc _), sp) ->
    (match Hashtbl.find_opt proof_results sp with Some facts -> facts | None -> [])
  | _ -> (match stmt_call e with
    | Some (A.EApp (A.EVar f, args, sp)) -> (
      match Hashtbl.find_opt lemma_call_sites sp with
      | None -> []
      | Some lfd -> (
        let theorem = Refine_post.assumed_return lfd in
        let fact (_, pred, _) = [ (pred, false) ] in
        (* At an eligible span [check_group] has already checked that this
           checker's resolution reaches the member the graph names. *)
        match !Refine_post.ih_at sp f.A.txt args with
        | Some r -> fact r
        | None -> (
          match resolve_call_arity ctx defs f.A.txt (List.length args), theorem with
          | Some (Some sg), Some p when (match sg.ret with Some (_, p1) -> p1 == p | None -> false) -> (
            match instantiate_ret sg args with
            | None -> []
            | Some r ->
              let pres =
                List.filter (fun (o : Obligation.t) -> o.Obligation.kind = Obligation.Precondition)
                  (Obligation.obligations_at sp)
              in
              if List.for_all (fun (o : Obligation.t) -> o.Obligation.verdict = Obligation.Proved) pres
                 && (pres <> [] || sg.refined = [])
              then begin
                Hashtbl.replace lemma_fact_spans sp ();
                fact r
              end
              else begin
                let msg =
                  Printf.sprintf
                    "this call of the lemma `%s` gives no facts: its precondition is not proved here, and \
                     a lemma is never run, so there is no check to fall back on"
                    f.A.txt
                in
                if quiet then ()
                else if !strict_verified then Err.error ~code:Err.Code.lemma_unproved_call errctx ~span:sp msg
                else Err.warning ~code:Err.Code.lemma_unproved_call errctx ~span:sp msg;
                []
              end)
          | _ ->
            if not quiet && Hashtbl.mem lemma_unadmitted lfd.A.fn_name.A.span then
              Err.warning ~code:Err.Code.lemma_unproved_call errctx ~span:sp
                (Printf.sprintf "this call of the lemma `%s` gives no facts: its theorem was not admitted"
                   f.A.txt);
            [])))
    | _ -> [])

(* The facts of the lemma calls [e] always evaluates, wherever they sit in it
   (todo 2026-11-02-lemma-facts-from-non-statement-calls): an argument, a
   `let` right-hand side (a named `let u = l(..)` too), a nested block's
   statements, an `if` condition or a `match` scrutinee.  Never a call under a
   branch, a lambda or the right operand of `&&`/`||`, which may not run.  [e]
   has been walked, so each call's preconditions are in the ledger, and each
   fact follows [lemma_call_facts]'s rules.  A fact naming anything [e] binds
   (or [extra] names) is dropped: it would be about the inner binding. *)
and inner_lemma_facts ~root errctx defs (ctx : rctx) ?(quiet = false) ?(extra = []) path lets sc re cb ce
    (e : A.expr) : (A.expr * bool) list =
  let bound = Refine_param.binder_occurrences [] e @ extra in
  (* Each call with whether its warning was already given: a nested block's
     statement-position call is warned by that block's own walk. *)
  let rec calls ~stmt acc (e : A.expr) =
    match e with
    | A.EProof ((A.PAssertBy _ | A.PExistsBy _), _) -> (e, false) :: acc
    | A.EApp (A.EVar { A.txt = "&&" | "||"; _ }, a :: _, _) -> calls ~stmt:false acc a
    | A.EApp (A.EVar _, args, sp) ->
      let acc = List.fold_left (calls ~stmt:false) acc args in
      if Hashtbl.mem lemma_call_sites sp then (e, stmt) :: acc else acc
    | A.EApp (f, args, _) -> List.fold_left (calls ~stmt:false) (calls ~stmt:false acc f) args
    | A.EBlock (es, _) ->
      List.fold_left
        (fun acc s ->
          match s with
          | A.ELet ({ A.bind_pat = A.PatWild _; bind_expr = c; _ }, _) -> calls ~stmt:true acc c
          | _ -> calls ~stmt:true acc s)
        acc es
    | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) -> List.fold_left (calls ~stmt:false) acc es
    | A.ELet (b, _) -> calls ~stmt:false acc b.A.bind_expr
    | A.EIf (c, _, _, _) -> calls ~stmt:false acc c
    | A.EMatch (x, _, _) | A.EField (x, _, _) | A.EAnnot (x, _, _) -> calls ~stmt:false acc x
    | _ -> acc
  in
  List.concat_map
    (fun (c, warned) ->
      List.filter
        (fun (p, _) -> not (expr_mentions bound p))
        (lemma_call_facts ~root errctx defs ctx ~quiet:(quiet || warned) path lets sc re cb ce c))
    (List.rev (calls ~stmt:false [] e))

(* A static `assert p` inside a lemma (I5): an [Assertion] obligation, and a
   fact for the rest of the block only when proved. *)
and lemma_assert ?(callee = "assert") ~root errctx defs (ctx : rctx) path lets sc re cb ce (p : A.expr) (sp : A.span) : bool =
  let vars = goal_vars_typed p in
  let tys = List.map snd vars in
  let base =
    { param_names = List.map fst vars;
      param_str = List.map (function Some (A.TyCon ({ A.txt = "String"; _ }, [])) -> true | _ -> false) tys;
      param_scalar = List.map Refine_scope.scalar_sort_of_param_ty tys;
      param_tys = tys; refined = []; ret = None; ret_sort = None; ret_ty = None }
  in
  let sg, args = goal_sig ~base base.param_names p in
  let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
  let out = ref None in
  check_call cx ~span:sp ~callee ~subject:Lemma_goal ~kind:Obligation.Assertion ~verdict_out:out sg args
    (List.hd sg.refined);
  !out = Some Obligation.Proved

(* The path a proof hint adds (todo 2026-11-06-proof-assert-by): each lemma
   call's theorem, and each assert or nested `assert … by` that is PROVED
   there, in order, on top of [path].  A hint never runs (erasure removes it),
   so nothing in it may be assumed unchecked (review C1).  A `let` in the hint
   retires facts about the names it rebinds (review C2); [hint_binders] then
   lets the caller drop every fact about a hint-bound name. *)
and hint_path ~root errctx defs (ctx : rctx) path lets sc re cb ce (hints : A.expr list) =
  List.fold_left
    (fun path (h : A.expr) ->
      match h with
      | A.EBlock (es, _) -> hint_path ~root errctx defs ctx path lets sc re cb ce es
      | _ when (match stmt_call h with
                | Some (A.EApp (_, _, sp)) -> Hashtbl.mem lemma_call_sites sp
                | _ -> false) ->
        lemma_call_facts ~root errctx defs ctx path lets sc re cb ce h @ path
      | A.EAssert (q, sp) ->
        if lemma_assert ~root errctx defs ctx path lets sc re cb ce q sp then (q, false) :: path else path
      | A.EProof ((A.PAssertBy _ | A.PExistsBy _), sp) ->
        (match Hashtbl.find_opt proof_results sp with Some facts -> facts @ path | None -> path)
      | A.ELet (b, _) -> path_shadow path (pat_binders b.A.bind_pat)
      | A.ELetFn (n, _, _, _, _) -> path_shadow path [ n.A.txt ]
      | _ -> path)
    path hints

(* The names a hint binds (its `let`s and local `fn`s, at any depth of block). *)
and hint_binders (hints : A.expr list) : string list =
  List.concat_map
    (fun (h : A.expr) ->
      match h with
      | A.EBlock (es, _) -> hint_binders es
      | A.ELet (b, _) -> pat_binders b.A.bind_pat
      | A.ELetFn (n, _, _, _, _) -> [ n.A.txt ]
      | _ -> [])
    hints

(* `assert P by hints`: [P] is proved under [path] plus the hints' facts.
   Ghost and static in every context (a function's too): never a runtime
   check, so only a proved [P] may be assumed afterwards.  A fact the hint
   produced about a name it binds is about the hint's own value, not the one
   [P] names, so it is dropped first. *)
and proof_assert_by ?callee ~root errctx defs (ctx : rctx) path lets sc re cb ce (p : A.expr) hints sp : bool =
  let bound = hint_binders hints in
  let hp = hint_path ~root errctx defs ctx path lets sc re cb ce hints in
  (* Inside the hint a `let` retired the outer facts about the names it
     rebinds; [P] is about the OUTER names, so those facts come back, and
     every fact that mentions a hint-bound name (about the inner value) goes. *)
  let hp =
    if bound = [] then hp
    else
      List.filter (fun (f, _) -> not (expr_mentions bound f)) hp
      @ List.filter (fun (f, _) -> expr_mentions bound f) path
  in
  lemma_assert ?callee ~root errctx defs ctx hp lets sc re cb ce p sp

(* `calc do e0 op1 e1 by h1 … end`: step i is `e(i-1) op_i e(i)`, proved with
   its own hint only; every proved step is a fact afterwards (together they
   give the chain's conclusion).  A step after a failed one is still checked,
   so each failure is reported by its own number. *)
and proof_calc ~root errctx defs (ctx : rctx) path lets sc re cb ce (e0 : A.expr) (steps : A.calc_step list) =
  let _, facts, _ =
    List.fold_left
      (fun (prev, facts, i) (st : A.calc_step) ->
        let sp = st.A.cs_span in
        let goal = A.EApp (A.EVar { A.txt = st.A.cs_op; A.span = sp }, [ prev; st.A.cs_rhs ], sp) in
        let ok =
          proof_assert_by ~callee:(Printf.sprintf "calc step %d" i) ~root errctx defs ctx path lets sc re cb ce goal
            st.A.cs_hint sp
        in
        (st.A.cs_rhs, (if ok then (goal, false) :: facts else facts), i + 1))
      (e0, [], 1) steps
  in
  facts

and visit_inner ~root errctx defs (ctx : rctx) (path : (A.expr * bool) list)
    (lets : launder) (sc : scope) (re : recenv) (cb : cbenv) (ce : contenv) (e : A.expr) : unit =
  let go = visit ~root errctx defs ctx path lets sc re cb ce in
  let go_path p = visit ~root errctx defs ctx p lets sc re cb ce in
  (match !ret_elem_demand with
   | Some (label, er, span, remaining, verdict) when List.exists (fun t -> t == e) !remaining ->
     remaining := List.filter (fun t -> t != e) !remaining;
     if not (check_ret_shape ~root errctx defs ctx path lets sc re cb ce ~span ~callee:label er e) then
       verdict := false
   | _ -> ());
  match e with
  | A.EAssert (p, sp) when in_static_proof () ->
    (match March_ast.Bounded_pred.opening p with
     | Some (March_ast.Bounded_pred.Claim, goal, A.EVar point) ->
       (match March_ast.Bounded_pred.forall_view goal with
        | Some q ->
          let body, complete =
            Refine_post.rename_free_checked ~proof_scope:true [q.binder.txt, point.txt] q.body in
          if complete then go body
        | None -> ())
     | _ -> go p);
    Hashtbl.replace proof_assertions sp (lemma_assert ~root errctx defs ctx path lets sc re cb ce p sp)
  | A.EProof (A.PExistsBy (goal, witness), sp) ->
    let module Q = March_ast.Bounded_pred in
    Hashtbl.remove proof_results sp;
    (match Q.exists_view goal, Hashtbl.find_opt Refine_reflect.proof_blocks sp with
     | Some q, Some None ->
       with_assert_proof (fun () ->
         let checkpoint = !Obligation.log in
         go witness;
         List.iter go (Q.domain_exprs q.domain);
         let claim = Q.open_at Q.Witness goal witness sp in
         let proved = lemma_assert ~callee:"exists witness" ~root errctx defs ctx path lets sc re cb ce claim sp in
         if proved && List.for_all (fun (o : Obligation.t) -> o.verdict = Obligation.Proved)
                        (Obligation.since checkpoint)
         then Hashtbl.replace proof_results sp [(mark_multiset_ops goal, false)]
         else
           let report = if !strict_verified then Err.error else Err.warning in
           report ~code:Err.Code.lemma_unproved errctx ~span:sp
             "Could not prove that the supplied witness is in the domain and satisfies the claim.")
     | Some _, evidence ->
       let reason = match evidence with
         | Some (Some why) -> why
         | _ -> "witness proofs must be inside a checked function body"
       in
       Err.error ~code:Err.Code.invalid_lemma errctx ~span:sp ("Invalid witness proof: " ^ reason)
     | None, _ -> ())
  | A.EProof (A.PAssertBy (goal, hint_list), sp) ->
    let module Q = March_ast.Bounded_pred in
    let hints = A.EBlock (hint_list, sp) in
    Hashtbl.remove proof_results sp;
    let invalid why =
      ignore (lemma_assert ~root errctx defs ctx path lets sc re cb ce goal sp);
      Err.error ~code:Err.Code.invalid_lemma errctx ~span:sp
        ("This proof block is invalid: " ^ why) in
    let bound = match Q.forall_view goal with
      | Some _ -> proof_exit_binders hints
      | None -> Refine_param.binder_occurrences [] hints
    in
    if List.exists (fun name -> expr_mentions_free name goal) bound then
      invalid "a hint binds a name used by the goal; rename the hint-local binding"
    else (match Hashtbl.find_opt Refine_reflect.proof_blocks sp with
    | None -> invalid "proof blocks must be inside a checked function body"
    | Some (Some why) -> invalid (why ^ "; proof hints must be total, pure, and use only reflected functions or lemmas")
    | Some None ->
      let opened =
        match Q.forall_view goal with
        | None -> Some (ctx, path, goal, hints, None)
        | Some q ->
          let stem = Printf.sprintf "%s$forall$%d$%d" q.binder.txt sp.A.start_line sp.A.start_col in
          let rec fresh i =
            let n = stem ^ "$" ^ string_of_int i in
            if List.mem n ctx.locals then fresh (i + 1) else n
          in
          let name = fresh 0 in
          let point = A.EVar { q.binder with txt = name } in
          let rename = Refine_post.rename_free_checked ~proof_scope:true [q.binder.txt, name] in
          let hints, hints_scoped = rename hints in
          let _, claim_scoped = rename q.body in
          if not (hints_scoped && claim_scoped) then None
          else
            let domain = Q.make { q with body = A.ELit (A.LitBool true, q.span) } in
            let guard = Q.open_at Q.Guard domain point sp in
            let claim = Q.open_at Q.Claim goal point sp in
            let inner = local_shadow ~spans:[name, q.binder.span] ctx [name] in
            Some (inner, (guard, false) :: path, claim, hints, Some (q.domain, domain))
      in
      match opened with
      | None -> invalid "the arbitrary value occurs in a hint the checker cannot scope"
      | Some (inner, inner_path, claim, hints, domain) ->
      with_assert_proof
        (fun () ->
          let checkpoint = !Obligation.log in
          (* Prove domain definedness before adding membership to the local
             path. An undefined bound must not make the proof vacuous. *)
          let domain_ok = match domain with
            | None -> true
            | Some (bounds, defined) ->
              List.iter go (Q.domain_exprs bounds);
              lemma_assert ~callee:"forall domain" ~root errctx defs ctx path lets sc re cb ce defined sp
          in
          if domain_ok then
            visit ~root errctx defs inner inner_path lets sc re cb ce (proof_body claim sp hints);
          let obs = Obligation.since checkpoint in
          let reached_goal (o : Obligation.t) =
            o.span = sp && o.kind = Obligation.Assertion && o.callee = "assert"
          in
          if domain_ok && List.exists reached_goal obs
             && List.for_all (fun (o : Obligation.t) -> o.verdict = Obligation.Proved) obs
          then Hashtbl.replace proof_results sp [(mark_multiset_ops goal, false)]
          else begin
            Hashtbl.remove proof_results sp;
            let msg = "this proof block is not proved; its goal gives no facts after the block"
              ^ March_ast.Bounded_pred.witness_hint goal in
            if !strict_verified then Err.error ~code:Err.Code.lemma_unproved errctx ~span:sp msg
            else Err.warning ~code:Err.Code.lemma_unproved errctx ~span:sp msg
          end))
  | A.EApp (A.EVar { A.txt = fname; _ }, args, sp) ->
    if Hashtbl.mem ih_watch sp then Hashtbl.replace ih_reached sp ();
    let metric_verdict = match Hashtbl.find_opt !term_sites sp with
     | Some site ->
       let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
       let out = ref None in
       check_call cx ~span:sp ~callee:fname ~subject:Decreases ~kind:Obligation.Termination
         ~verdict_out:out site.Refine_term.ms_sig site.Refine_term.ms_args site.Refine_term.ms_rp;
       !out
     | None ->
       (match !report_metrics with
        | Some report when not report.needs_recheck ->
          (match Hashtbl.find_opt report.sites sp with
           | Some site ->
             let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
             check_report_metric report cx ~span:sp ~callee:fname site
           | None -> None)
        | _ -> None)
    in
    (match metric_verdict with
     | Some v -> Hashtbl.replace term_verdicts sp
         (v :: Option.value ~default:[] (Hashtbl.find_opt term_verdicts sp))
     | None -> ());
    let resolved = resolve_call_arity ctx defs fname (List.length args) in
    let callee =
      match fname, args with
      (* A send on a session channel whose current step declares a refined
         payload: the payload is obliged like a call argument
         ([chan_send_sig]). *)
      | ("Chan.send", [ ch; _ ] | "MPST.send", [ ch; _; _ ])
        when chan_send_sig ~callee:fname ~arity:(List.length args) ch sp <> None ->
        chan_send_sig ~callee:fname ~arity:(List.length args) ch sp
      | _ ->
      match resolved with Some (Some sg) -> Some sg | _ -> List.assoc_opt fname cb
    in
    let argument_facts =
      match callee, fname with
      | _, ("&&" | "||") -> []
      | Some sg, _ when sg.refined <> [] ->
        List.filter_map (fun a ->
          Option.map (fun fact ->
            let checkpoint = !Obligation.log in
            go a;
            (a, checked_call_fact checkpoint (Some fact))) (quantified_call_fact ctx defs a)) args
      | _ -> []
    in
    (match callee with
     | Some sg ->
       let path = List.concat_map snd argument_facts @ path in
       let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
       let mark = errctx.Err.diagnostics in
       (* An argument naming a `let`-bound tuple or record literal is
          checked as the literal ([let_value_arg]). *)
       let call_args = List.map (let_value_arg lets) args in
       List.iter (fun rp -> check_call cx ~span:sp ~callee:fname sg call_args rp) sg.refined;
       add_run_note ctx errctx mark ~span:sp ~fname args;
       add_total_twin_note ctx errctx mark ~span:sp ~fname args;
       check_pass_sites ~dom_fact:(pass_site_dom_fact cx ctx defs cb ce ~span:sp ~callee:fname sg args)
         ~root errctx defs ctx path lets sc re cb ~span:sp ~callee_name:fname sg args;
       check_arg_elements ~root errctx defs ctx path lets sc re cb ce ~span:sp ~callee:fname sg args;
       check_pass_site_elements ~root errctx defs ctx path lets sc re cb ce ~span:sp sg args
     (* TRULY unresolved — not a named function (refined or not: [Some None]
        is a real, unrefined callee and the call is its), not a callback or
        local: an ambiguous `impl` method resolves by its receiver's type. *)
     | None when resolved = None && not (List.mem fname ctx.locals) ->
       check_impl_dispatch ~root errctx defs ctx path lets sc re ~span:sp fname args
     | None -> ());
    (* An annotated accumulator (fold-invariants design phase 4): its
       invariant is checked here, once per call, and recorded as an
       obligation on the parameter.  Proved, the lambda's body assumes it of
       that parameter (below), and the call's result carries it
       ([Refine_resolve.annotated_acc_facts], read by [postcond_of] for a
       `let` binding the call).  Not proved: neither, and the entry of an
       earlier walk is withdrawn. *)
    let acc_inv =
      match callee with
      | Some csg ->
        (match annotated_acc_of ctx defs cb ~span:sp fname csg args with
         | Some aa ->
           let lam_span = match aa.aa_lam with A.ELam (_, _, lsp) -> lsp | _ -> sp in
           let v = annotated_invariant ~root defs ctx path lets sc re cb ce ~span:sp fname csg aa in
           record_acc_invariant errctx ~callee:fname aa v;
           (match v with
            | `Proved ->
              Hashtbl.replace annotated_acc_facts lam_span (aa.aa_lam, aa.aa_inv);
              Some aa
            | `Unproved _ ->
              Hashtbl.remove annotated_acc_facts lam_span;
              None)
         | None -> None)
      | None -> None
    in
    (* An INLINE lambda at a pass site the check above obliged may assume its
       own parameter refinements: the only way to call it is through the
       callee's domain, which was just proved (or reported) to imply them.
       Any other lambda argument stays stripped. *)
    List.iteri
      (fun i a ->
        match a, callee with
        (* A proved annotated accumulator: that parameter assumes its
           annotation (every value [g] hands it met the invariant, design
           §2.2); the others take their element fact or nothing, as for any
           lambda argument ([lambda_domain_params], over the arguments with
           the annotation erased, so its own-annotation guard does not
           decline the siblings).  An annotated parameter a curried peel
           found inside is not in [ps]: its inner lambda takes the ordinary
           walk. *)
        | A.ELam (ps, body, _), Some csg when (match acc_inv with Some aa -> aa.aa_arg = i | None -> false) ->
          let aa = Option.get acc_inv in
          let others =
            match lambda_domain_params ctx defs cb ce fname csg aa.aa_args i with
            | Some ps' when List.length ps' = List.length ps -> ps'
            | _ -> strip_params_refinements ps
          in
          let ps' = List.map2 (fun (o : A.param) (q : A.param) -> if o == aa.aa_param then o else q) ps others in
          visit_lambda ~root errctx defs ctx path lets sc re cb ce ~assume:true ps' body
        | A.ELam (ps, body, _), Some csg
          when (match callable_sig_of_actual ctx defs cb a with
                | Some (_, gsg) -> pass_site_obligation ~inline_lambda:true csg i gsg ~span:sp <> None
                | None -> false) ->
          visit_lambda ~root errctx defs ctx path lets sc re cb ce ~assume:true ps body
        (* …and a lambda whose parameter the element rule gives a DOMAIN fact
           (`List.map(pos, fn y -> need(y))`: every `y` came from `pos`,
           2026-09-18 plan §4.4) assumes exactly that fact. *)
        | A.ELam (_, body, _), Some csg
          when lambda_domain_params ctx defs cb ce fname csg args i <> None ->
          (match lambda_domain_params ctx defs cb ce fname csg args i with
           | Some ps' -> visit_lambda ~root errctx defs ctx path lets sc re cb ce ~assume:true ps' body
           | None -> go a)
        | a, _ -> if not (List.exists (fun (visited, _) -> visited == a) argument_facts) then go a)
      args
  | A.EApp (f, args, _) -> go f; List.iter go args
  (* Constructing an actor MESSAGE is the obligation site for its handler's
     parameter refinements — see [Refine_scope.collect_handler_sigs].  A
     message constructor is checked exactly like a call to the handler. *)
  | A.ECon (c, args, sp) ->
    let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
    (match handler_resolution e c.A.txt with
     | `Unresolved cands ->
       let reason = Obligation.Message_unresolved (bare_ctor c.A.txt) in
       let preds =
         List.sort_uniq compare
           (List.concat_map (fun sg -> List.map (fun rp -> pred_str rp.pred) sg.refined) cands) in
       List.iter
         (fun predicate ->
           Obligation.record
             { Obligation.span = sp; callee = c.A.txt; predicate; verdict = Obligation.Skipped reason
             ; kind = Obligation.Precondition; inst = None };
           if !strict_verified then
             Err.error ~code:Err.Code.refinement_unverified errctx ~span:sp
               (Printf.sprintf
                  "`cap verified` module: cannot verify precondition `%s` on `%s` (%s: %s)"
                  predicate c.A.txt (Obligation.reason_name reason) (Obligation.reason_detail reason)))
         preds
     | `Sig sg ->
       List.iter (fun rp -> check_call cx ~span:sp ~callee:c.A.txt sg args rp) sg.refined;
       (* …and its container parameters' ELEMENT refinements, read at this
          construction's arguments exactly as a call's are (the handler body
          assumes them; see [Refine_scope.collect_handler_sigs]). *)
       check_arg_elements ~root errctx defs ctx path lets sc re cb ce ~span:sp ~callee:c.A.txt sg args
     | `None ->
       (* …and a VARIANT constructor with a refined argument, the same way
          ([Refine_scope.collect_ctor_sigs]; the two tables never share a
          name, each having withdrawn it on the clash). *)
       (match Hashtbl.find_opt !ctor_sigs.by_ctor (bare_ctor c.A.txt) with
        | Some sg ->
          List.iter (fun rp -> check_call cx ~span:sp ~callee:c.A.txt sg args rp) sg.refined;
          (* …and its container-typed arguments' ELEMENT refinements
             (`W(List({Int | _ > 0}))`), exactly as a record literal's
             fields: [ctor_sig_of_fields] named the positions `$0`, `$1`, …,
             so the arguments are paired with them by position.  A
             positional argument has no sibling name a slot could mean, so
             an open slot here is a free name and takes the same recorded
             skip. *)
          if List.length args = List.length sg.param_names then
            check_field_elements ~root errctx defs ctx path lets sc re cb ce ~span:sp ~callee:c.A.txt
              sg (List.combine sg.param_names args) ~only:None
        | None -> ()));
    List.iter go args
  | A.EAtom (_, args, _) | A.ETuple (args, _) -> List.iter go args
  | A.EBlock (es, _) ->
    (* Thread the path context, the refined-local scope AND the callee env
       left-to-right: a `let` extends the scope (and, for a bare-alias RHS,
       the callee env); an `assert(p)` (used as an `assume`) extends the path
       so a later call can rely on p.

       A block-level `fn f(...) do ... end` (ELetFn) is itself a SIBLING
       block statement, not nested inside — [visit]'s dedicated [A.ELetFn]
       case only descends into that local function's OWN body, so its bound
       name must ALSO be retired here for the statements that follow it in
       this block.  It carries no [scope]/[recenv] fact of its own (those
       channels track Int/String/ADT VALUES, and a function name is never
       one), but it always shadows [cbenv]: a same-named outer refined
       callback parameter must not keep being checked against calls to this
       new, unrelated local function.

       Explicit recursion rather than a fold because an [ELetFn] needs to see
       the statements AFTER it: whether its name escapes there decides
       whether its own body may assume its parameter refinements — see
       [visit_local_fn]. *)
    let rec loop (ctx, path, lets, sc, re, cb, ce) = function
      | [] -> ()
      | e :: rest ->
           let checkpoint = !Obligation.log in
           (* A block-level `fn` is walked by [visit_local_fn], which also
              returns the [cbenv] entry that obliges the calls after it (or
              [None] when it carries no contract at all).  Everything else
              takes the ordinary walk. *)
           let local_fn_entry =
             match e with
             | A.ELetFn (n, ps, ret_ty, body, sp) ->
               Some (visit_local_fn ~root errctx defs ctx path lets sc re cb ce ~rest n ps ret_ty body sp)
             (* `let g = fn (ps) -> body` is a local function in every respect
                that matters here — a name, parameters, a body, and later
                statements that call or pass it — so it takes the same walk,
                and the same escape rule, as `fn g(ps) do body end`. *)
             | A.ELet ({ A.bind_pat = A.PatVar g; bind_expr = A.ELam (ps, body, lsp); _ }, _) ->
               Some (visit_local_fn ~root errctx defs ctx path lets sc re cb ce ~rest g ps None body lsp)
             | _ -> visit ~root errctx defs ctx path lets sc re cb ce e; None
           in
           (* An annotated `let`'s refinement is checked against its bound
              expression HERE, against the scope as it stands BEFORE the
              binding — exactly as a call's arguments are checked against the
              caller's pre-call scope.  Doing it after [scope_add_binding]
              would let the annotation discharge itself. *)
           let annot_proved =
             match e with
             | A.ELet (b, _) ->
               let ext names =
                 let cx =
                   cx_of ~root errctx defs (local_shadow ctx names) path lets sc re (cb_shadow cb names)
                     (cont_shadow ce names)
                 in
                 (cx.postcond, cx.demand)
               in
               check_let_annotation ~ext ~root errctx defs ctx path lets sc re b
             | _ -> None
           in
           (* A container-typed annotation (`let ys : List({Int | p}) = …`)
              is an element obligation on the bound expression, checked
              against the scope BEFORE the binding like [check_let_annotation];
              only a proof admits `ys` into the container env. *)
           let elem_proved =
             match e with
             | A.ELet (({ A.bind_pat = A.PatVar n; _ } as b), _) ->
               (match elem_refinement b.A.bind_ty with
                | Some er ->
                  check_elements ~root errctx defs ctx path lets sc re cb ce ~span:n.A.span
                    ~callee:(Printf.sprintf "let %s" n.A.txt) er b.A.bind_expr
                | None -> false)
             | _ -> false
           in
           (* A `let`/local-`fn` binder also retires the name for CALLEE
              RESOLUTION in the statements that follow — see [local_shadow]. *)
           let ctx' =
             match e with
             (* A plain `let n = …` records its binder's span, so a later
                call reads `n`'s typechecked sort ([rctx.binds]). *)
             | A.ELet (({ A.bind_pat = A.PatVar n; _ } as b), _) ->
               local_shadow ~spans:[ (n.A.txt, n.A.span) ] ctx (pat_binders b.A.bind_pat)
             | A.ELet (b, _) ->
               local_shadow ~spans:(pat_binder_spans b.A.bind_pat) ctx (pat_binders b.A.bind_pat)
             | A.ELetFn (n, _, _, _, _) -> local_shadow ctx [ n.A.txt ]
             | _ -> ctx
           in
           let path' =
             match e with
             | _ when (match stmt_call e with
                       | Some (A.EApp (_, _, sp)) -> Hashtbl.mem lemma_call_sites sp
                       | _ -> false) ->
               let facts = lemma_call_facts ~root errctx defs ctx path lets sc re cb ce e in
               Option.iter
                 (fun table ->
                   let claims = List.filter_map (fun (p, neg) -> if neg then None else Some p) facts in
                   Hashtbl.replace table (T.span_of_expr e) claims)
                 ctx.actor_facts;
               facts @ path
             (* A lemma is never run, so its `assert` is a fact only once
                proved; a function's runs, also in its result walk. *)
             | A.EAssert (p, sp) when in_static_proof () ->
               if Hashtbl.find_opt proof_assertions sp = Some true then (p, false) :: path else path
             | A.EAssert (p, _) -> (p, false) :: path
             | A.EProof ((A.PAssertBy _ | A.PExistsBy _ | A.PCalc _), sp) ->
               (match Hashtbl.find_opt proof_results sp with Some facts -> facts @ path | None -> path)
             (* A `let` REBINDS its names: retire any fact about them first
                (the shadow discipline every other channel obeys), then, for
                an admitted RHS shape, push `n == rhs` as an ordinary path
                fact — reusing the same translator and the same retirement
                rule that already protects [check_call]'s other path facts,
                so a later rebinding of anything `rhs` mentions retires this
                equality too. *)
             | A.ELet (b, _) ->
               let names = pat_binders b.A.bind_pat in
               let path = path_shadow path names in
               (match b.A.bind_pat, b.A.bind_expr with
                (* A self-referential RHS (`let k = k - 100`) resolves both
                   occurrences of `k` to the SAME SMT constant once pushed,
                   turning the equality into a (usually unsatisfiable)
                   constraint on the OLD value rather than a definition of
                   the new one — see the whole-plan review's finding 1.
                   [names] is exactly the set [path_shadow] just retired
                   facts about, so require the RHS to mention none of them. *)
                | A.PatVar n, rhs
                  when let_rhs_admitted ctx rhs && not (expr_mentions names rhs) ->
                  let sp = n.A.span in
                  let eq =
                    A.EApp
                      ( A.EVar { A.txt = "=="; A.span = sp }
                      , [ A.EVar { A.txt = n.A.txt; A.span = sp }; rhs ]
                      , sp )
                  in
                  (eq, false) :: path
                (* An `if`-shaped RHS: push the DISJUNCTION
                   `(g && n == a) || (not g && n == b)` rather than a flat
                   equality, since the value depends on which arm ran.  This
                   is what lets `let c = if x < 1 do 1 else x end` discharge a
                   `{Int | _ > 0}` obligation when the else-arm's guard
                   supplies the bound — `stdlib/list.march`'s `csize2`, the
                   one site of its kind in the whole stdlib (see
                   specs/progress/2026-09-16-refine-skip-census.md).

                   Both arms must be admitted RHS shapes and the GUARD must
                   translate, or nothing is pushed: a dropped guard would
                   leave `n == a || n == b` claiming the value is one of two
                   things under no condition at all, which is weaker than
                   silence in the direction that matters (it is a fact about
                   `n` the checker cannot discharge but a later shadowing
                   pass must still retire).  The self-mention guard applies to
                   all three sub-expressions for the same reason it applies to
                   a flat RHS. *)
                | A.PatVar n, A.EIf (g, a, b, _)
                  when let_rhs_admitted ctx a && let_rhs_admitted ctx b
                       && not (expr_mentions names g)
                       && not (expr_mentions names a)
                       && not (expr_mentions names b) ->
                  let sp = n.A.span in
                  let var = A.EVar { A.txt = n.A.txt; A.span = sp } in
                  let app op args = A.EApp (A.EVar { A.txt = op; A.span = sp }, args, sp) in
                  let arm cond value = app "&&" [ cond; app "==" [ var; value ] ] in
                  let disj =
                    app "||"
                      [ arm g a; arm (app "not" [ g ]) b ]
                  in
                  (disj, false) :: path
                | _ -> path)
             | A.ELetFn (n, _, _, _, _) -> path_shadow path [ n.A.txt ]
             | _ -> path
           in
           (* Opaque names (re-review of fece9d212): the binder of a `let`
              whose value the path does not pin down, and every name whose
              defining fact this rebinding retires, are tagged
              ([opaque_name_marker]), so no solver model naming them is taken
              as a definite counterexample.  Pinned down: a literal, an
              admitted equality (pushed above), and a comparison or connective
              ([predicate_shaped], read through [lets] by [check_call]), each
              not mentioning its own binder or a name already tagged. *)
           let path' =
             match e with
             | A.ELet (b, _) ->
               let names = pat_binders b.A.bind_pat in
               let tagged = path_opaque_names path in
               let untied =
                 untied_by_rebinding path names
                 @ List.filter_map
                     (fun (k, rhs) ->
                       if (not (List.mem k names)) && expr_mentions names rhs then Some k else None)
                     lets
                 @ List.filter_map
                     (fun (k, (_, q, _)) ->
                       if (not (List.mem k names)) && expr_mentions names q then Some k else None)
                     sc
               in
               let pinned =
                 match b.A.bind_pat, b.A.bind_expr with
                 | A.PatVar _, rhs when expr_mentions names rhs || expr_mentions tagged rhs -> false
                 | A.PatVar _, A.ELit _ -> true
                 | A.PatVar _, rhs when let_rhs_admitted ctx rhs -> true
                 | A.PatVar _, A.EIf (_, a, b', _) -> let_rhs_admitted ctx a && let_rhs_admitted ctx b'
                 | A.PatVar _, rhs -> predicate_shaped rhs
                 | _ -> false
               in
               tag_opaque path' (untied @ if pinned then [] else names)
             | A.ELetFn (n, _, _, _, _) -> tag_opaque path' [ n.A.txt ]
             | _ -> path'
           in
           (* …and the lemma calls inside the statement (an argument, a
              right-hand side, a nested block), as a statement-position call
              gives its own above. *)
           let path' =
             match stmt_call e with
             | Some (A.EApp (_, _, sp)) when Hashtbl.mem lemma_call_sites sp -> path'
             | _ ->
               let extra = match e with A.ELet (b, _) -> pat_binders b.A.bind_pat | _ -> [] in
               inner_lemma_facts ~root errctx defs ctx ~extra path lets sc re cb ce e @ path'
           in
           let path' =
             let rhs, bound = match e with
               | A.ELet (b, _) -> b.A.bind_expr, pat_binders b.A.bind_pat
               | _ -> e, []
             in
             let facts = checked_call_fact checkpoint (quantified_call_fact ctx defs rhs) in
             List.filter (fun (p, _) -> not (expr_mentions bound p)) facts @ path'
           in
           (* The laundering channel: retire first (both the key and any entry
              whose RHS mentions a rebound name — see [launder]), then record a
              single-name binding whose RHS is a direct application, so a later
              guard on that name can be traced back to the call it launders.
              Any [A.EApp] qualifies — [alias_withdrawal_cause] re-checks the
              recorded RHS against the withdrawn spelling and the obligation's
              own subject, so recording a non-measure application costs nothing
              but the entry. *)
           let lets' =
             match e with
             | A.ELet (b, _) ->
               let names = pat_binders b.A.bind_pat in
               let lets = launder_shadow lets names in
               (match b.A.bind_pat, b.A.bind_expr with
                (* Not when the RHS reads the name it binds (`let k =
                   f(k)`, or a lambda capturing `k`): the entry is read at
                   the obligation, where `k` is already the new binding, so
                   `k == f(k)` would be about the wrong value (review of
                   reflection phase 5; [push_tuple_projs] has the same rule).
                   [expr_mentions] looks inside lambda bodies. *)
                | A.PatVar n, (A.EApp _ as rhs)
                  when expr_mentions [ n.A.txt ] rhs
                       (* Test-only: the RED control of this rule. *)
                       && Sys.getenv_opt "MARCH_REFLECT_PERTURB" <> Some "let-self-ref" ->
                  lets
                | A.PatVar n, (A.EApp _ as rhs) -> (n.A.txt, rhs) :: lets
                (* A constructor value, `let a = AMsg(f, t)`: stage 2 reads
                   the entry as `a == AMsg(f, t)` ([Refine_call.check_call]),
                   as it reads a reflected call's.  Without it an `assert`
                   naming `a` was `reflect-fuel` while the same assert with
                   the constructor written inline proved (todo
                   2026-11-06-lemma-checker-let-quirks).  No other consumer
                   of [lets] reads a constructor entry. *)
                | A.PatVar n, (A.ECon _ as rhs)
                  when Refine_scope.let_ctor_value rhs && not (expr_mentions [ n.A.txt ] rhs) ->
                  (n.A.txt, rhs) :: lets
                (* `let (yes, no) = g(…)`: each component, as a projection of
                   the call (leftovers design 2026-10-18 §5.4). *)
                | A.PatTuple _, _ -> push_tuple_projs lets ~names b.A.bind_pat b.A.bind_expr
                (* A lambda, for an abstract refinement instantiated from the
                   name (`let f = fn y -> y > 0` then `filter(ys, f)`); the
                   alias arm below copies it forward like an application. *)
                | A.PatVar n, (A.ELam _ as rhs) -> (n.A.txt, rhs) :: lets
                (* A tuple or record literal ([is_let_value]), so a call that
                   passes the name is checked against the literal
                   ([let_value_arg]).  Not when it reads the name it binds. *)
                | A.PatVar n, rhs when is_let_value rhs && not (expr_mentions [ n.A.txt ] rhs) ->
                  (n.A.txt, rhs) :: lets
                (* A `let n = a` where `a` is ITSELF a laundered name copies the
                   underlying application forward under the new name, so the chain
                   extends to any depth without extra lookup machinery at use time.
                   `lets` is most-recent-first and already shadow-disciplined by
                   [launder_shadow] above, so `List.assoc_opt` finds the live entry. *)
                | A.PatVar n, A.EVar { A.txt = y; _ } ->
                  (match List.assoc_opt y lets with
                   | Some rhs -> (n.A.txt, rhs) :: lets
                   | None -> lets)
                | _ -> lets)
             | A.ELetFn (n, _, _, _, _) -> launder_shadow lets [ n.A.txt ]
             | _ -> lets
           in
           let sc' =
             match e with
             (* An annotation that was NOT proved grants no fact — it is
                retired rather than admitted, so no later goal can be
                discharged by a premise this binding failed to establish. *)
             | A.ELet (b, _) when annot_proved = Some false ->
               scope_shadow sc (pat_binders b.A.bind_pat)
             | A.ELet (b, _) ->
               let sc' = scope_add_binding ~postcond:(postcond_of ~cb ctx defs) sc b in
               (* §2c, scalar half: `let x = List.head(xs)` with `head :
                  {List(a) | …} -> a` and `xs : List({Int | p})` gives `x` the
                  element refinement `p` as a scope fact. *)
               (match b.A.bind_pat, b.A.bind_expr with
                | A.PatVar n, A.EApp (A.EVar { A.txt = fname; _ }, args, _)
                  when not (List.mem_assoc n.A.txt sc') ->
                  (match
                     parametric_return ~entry_of:(container_entry_of_expr ctx defs cb ce) ctx defs cb
                       fname args
                   with
                   (* [scope_add_binding]'s self-rebinding guard, which this
                      arm lacked: `let n = List.head(xs)` under `xs :
                      List({Int | _ < n})` (or `List.head(below(n))`, since
                      phase 4) would file `n : {_ < n}` about the NEW `n`,
                      a contradiction that proves anything. *)
                   | Some (`Scalar ((_, q, _) as r)) when not (self_mentioning b.A.bind_pat q) ->
                     (n.A.txt, r) :: sc'
                   | _ -> sc')
                (* `let (v, c2) = Chan.recv(c)` (or `MPST.recv(ep, Role)`) at a step with a refined
                   payload: `v` has that refinement (the sender was obliged
                   to establish it at its `Chan.send`). *)
                | A.PatTuple (A.PatVar v :: _, _),
                  A.EApp (A.EVar { A.txt = "Chan.recv"; _ }, [ ch ], sp)
                | A.PatTuple (A.PatVar v :: _, _),
                  A.EApp (A.EVar { A.txt = "MPST.recv"; _ }, [ ch; _ ], sp) ->
                  (match Refine_scope.refined_param_ty (chan_payload_ty `Recv ch sp) with
                   | Some ((_, q, _) as r) when not (self_mentioning b.A.bind_pat q) ->
                     (v.A.txt, r) :: sc'
                   | _ -> sc')
                | _ -> sc')
             | _ -> sc
           in
           let re' = match e with A.ELet (b, _) -> recenv_add_binding re b | _ -> re in
           (* A `let` that brings a record-typed variable into [recenv] also
              brings its refined fields' facts — see [field_facts]. *)
           let path' =
             match e with
             | A.ELet ({ A.bind_pat = A.PatVar n; _ }, sp) ->
               (match List.assoc_opt n.A.txt re' with
                | Some s -> path' @ facts_of_recenv_entry ~span:sp (n.A.txt, s)
                | None -> path')
             | _ -> path'
           in
           let cb' =
             match e with
             | A.ELet ({ A.bind_pat = A.PatVar g; _ }, _)
               when (match local_fn_entry with Some (Some _) -> true | _ -> false) ->
               (match local_fn_entry with
                | Some (Some sg) -> (g.A.txt, sg) :: cb_shadow cb [ g.A.txt ]
                | _ -> cb)
             | A.ELet (b, _) -> cb_add_binding ctx defs cb b
             (* The local's own contract, so a later `n(...)` is obliged by
                it exactly like a call through a refined callback parameter
                ([resolve_call] refuses the name — [local_shadow] retired it
                just above — and [EApp] falls through to this env). *)
             | A.ELetFn (n, _, _, _, _) ->
               (match local_fn_entry with
                | Some (Some sg) -> (n.A.txt, sg) :: cb_shadow cb [ n.A.txt ]
                | _ -> cb_shadow cb [ n.A.txt ])
             | _ -> cb
           in
           let ce' =
             match e with
             | A.ELet (b, _) ->
               let ce' = cont_add_binding ~proved:elem_proved ce b in
               (* §2c, the parametric rule, container half: `let h = first(xs)`
                  with `first : List(a) -> Option(a)` puts `h` in the env as
                  `Option` with slot `a` = `xs`'s slot for `a` — and, since
                  Phase 1 of the 2026-09-18 plan, any right-hand side
                  [container_entry_of_expr] resolves (nested calls, a callee's
                  proved declared return).  Resolved against the env BEFORE
                  the binding, so `let xs = reverse(xs)` reads the old `xs`. *)
               (match b.A.bind_pat with
                | A.PatVar n when not (List.mem_assoc n.A.txt ce') ->
                  (match container_entry_of_expr ctx defs cb ce b.A.bind_expr with
                   (* An instantiated relational entry naming the bound name
                      itself (`let k = g(k)`) would be about the NEW `k`:
                      not stored (phase 4; a closed entry names nothing). *)
                   | Some entry when elem_entry_mentions [ n.A.txt ] entry -> ce'
                   | Some entry -> (n.A.txt, entry) :: ce'
                   | None -> ce')
                | _ -> ce')
             | A.ELetFn (n, _, _, _, _) -> cont_shadow ce [ n.A.txt ]
             | _ -> ce
           in
           (match e with
            (* `reveal f`: [f]'s definition is usable by the rest of this
               block only ([Reflect_state.resolve_site]). *)
            | A.EProof (A.PReveal (A.EVar { A.txt = f; _ }), _) ->
              let saved = !Reflect_state.revealed in
              Reflect_state.revealed := f :: saved;
              Fun.protect
                ~finally:(fun () -> Reflect_state.revealed := saved)
                (fun () -> loop (ctx', path', lets', sc', re', cb', ce') rest)
            | _ -> loop (ctx', path', lets', sc', re', cb', ce') rest)
    in
    loop (ctx, path, lets, sc, re, cb, ce) es
  | A.ELet (b, _) -> go b.A.bind_expr
  (* A lambda's and a block-level `fn`'s OWN parameter refinements are walked
     STRIPPED from [scope] (the [strip_params_refinements] below), exactly as
     a non-adoptable `impl` method's are in [visit_fn]: no call through either
     binder is obliged by them yet (see
     specs/plans/2026-09-13-refinement-enforcement-holes-plan.md, phases 1-2),
     so admitting them let a body discharge `need(n)` from a `n > 0` nobody
     ever proved — `cap verified` accepted `g(0)`.  The names are still
     shadowed in every channel, and [recenv]/[cbenv] still see the declared
     types: a record sort or a callback signature is not a fact about the
     parameter's VALUE, only about its shape. *)
  | A.ELam (ps, body, _) ->
    visit_lambda ~root errctx defs ctx path lets sc re cb ce ~assume:false ps body
  | A.ELetFn (n, ps, _, body, _) ->
    with_no_ret_demand @@ fun () ->
    let names = n.A.txt :: List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
    let sc = scope_shadow sc [ n.A.txt ] in
    let re = recenv_shadow re [ n.A.txt ] in
    let cb = cb_shadow cb [ n.A.txt ] in
    let ctx = local_shadow ~spans:(param_spans ps) ctx names in
    visit ~root errctx defs ctx (path_shadow path names) (launder_shadow lets names)
      (List.fold_left scope_add_param sc (strip_params_refinements ps))
      (List.fold_left recenv_add_param re ps)
      (List.fold_left cb_add_param cb ps)
      (cont_add_params (cont_shadow ce [ n.A.txt ]) ps)
      body
  | A.EMatch (subj, branches, _) ->
    go subj;
    (* An arm's constructor as the scrutinee's datatype's (2026-11-02): by
       the scrutinee's type where the typechecker pins one datatype, else by
       a name only one datatype declares.  [None]: no tag fact. *)
    let subj_adt = tc_adt_at (March_typecheck.Typecheck.span_of_expr subj) in
    let arm_ctor (c : string) : string option = Option.map snd (resolve_tested_ctor subj_adt c) in
    ignore
    @@ List.fold_left
      (fun (earlier : A.branch list) (br : A.branch) ->
        let binders = pat_binders br.A.branch_pat in
        (* Opaque names (re-review of fece9d212): names whose defining fact
           this rebinding retires, and the binders themselves unless they
           destructure an untagged variable (a parameter or a pinned
           local), whose components are as free as it is. *)
        let opaque_here =
          let tagged = path_opaque_names path in
          let untied =
            untied_by_rebinding path binders
            @ List.filter_map
                (fun (k, rhs) -> if (not (List.mem k binders)) && expr_mentions binders rhs then Some k else None)
                lets
            @ List.filter_map
                (fun (k, (_, q, _)) -> if (not (List.mem k binders)) && expr_mentions binders q then Some k else None)
                sc
          in
          let free_subj =
            match subj with
            | A.EVar s -> (not (List.mem s.A.txt tagged)) && not (List.mem s.A.txt binders)
            | _ -> false
          in
          untied @ if free_subj then [] else binders
        in
        (* A pattern binder shadows a same-named refined outer local. *)
        let sc = scope_shadow sc binders in
        (* …and a same-named fact in the path context, for the same reason. *)
        let path = tag_opaque (path_shadow path binders) opaque_here in
        (* …and a same-named laundered-guard fact — see [launder]. *)
        let lets = launder_shadow lets binders in
        (* A SINGLE-arm, guard-free, irrefutable tuple `match` on a call binds
           its components exactly as `let (a, b) = g(…)` does (leftovers
           design 2026-10-18 §5.4); any other `match` binds none. *)
        let lets =
          match branches, br.A.branch_guard with
          | [ _ ], None -> push_tuple_projs lets ~names:binders br.A.branch_pat subj
          | _ -> lets
        in
        (* …and a same-named callback/alias fact — see [cbenv]. *)
        let cb = cb_shadow cb binders in
        (* …and a same-named container fact — see [contenv]; the OUTER env is
           kept for the element facts a `Cons`/`Some` pattern on a
           container-typed scrutinee hands its binders, below. *)
        let ce_outer = ce in
        let ce = cont_shadow ce binders in
        (* …and a same-named GLOBAL FUNCTION, for callee resolution. *)
        let ctx = local_shadow ~spans:(pat_binder_spans br.A.branch_pat) ctx binders in
        (* …and a same-named record IDENTITY, so an inner binder is not
           reflected as the outer record's SMT constant.  A bare `PatVar`
           binder on a record-typed variable scrutinee then re-enters the env
           under the NEW name: `match d do c -> …` makes `c` the same value as
           `d`, so sharing one constant is correct.  Looked up in the OUTER env
           on purpose — `match c do c -> …` must find the pre-shadow entry. *)
        let re_outer = re in
        let re = recenv_shadow re binders in
        let re =
          match subj, br.A.branch_pat with
          | A.EVar s, A.PatVar n ->
            (match List.assoc_opt s.A.txt re_outer with
             | Some sort -> (n.A.txt, sort) :: re
             | None -> re)
          | _ -> re
        in
        (* A record DESTRUCTURED OUT OF AN ADT PAYLOAD — `match b do Wrap(c) ->
           …` where `Wrap` carries a record.  Such a binder is a record-typed
           variable exactly like a record-typed PARAMETER, and [recenv] is what
           lets a field guard (`if c.port <= 0 do …`) attach to it; without an
           entry the guard's `c.port` translated to nothing and every call
           taking `c` was skipped.  The plain-parameter spelling of the same
           code was checked, so the two disagreed.

           The positional field's SMT sort is already recorded by ADT
           registration, and [is_record_sort] distinguishes a record from a
           plain variant — only records have selectors to project.  Only a
           DIRECT `PatVar` sub-pattern is registered; a deeper nested pattern
           has no single name to attach the identity to and is left alone
           (silence).

           Retirement needs no new code: the entry is added AFTER
           [recenv_shadow] above, and every binding construct inside the arm
           already retires a name it rebinds from [recenv].  Like a parameter's
           entry it carries NO predicate — the constant is wholly
           unconstrained, so on its own it proves nothing in either direction
           and the call stays skipped unless the path context settles it. *)
        let re =
          match br.A.branch_pat with
          | A.PatCon (ctor, subpats) ->
            let sorts =
              match arm_ctor ctor.A.txt with
              | Some k -> (try Hashtbl.find ctor_field_sorts k with Not_found -> [])
              | None -> []
            in
            if List.length subpats <> List.length sorts then re
            else
              List.fold_left2
                (fun re sub srt ->
                  match sub, srt with
                  | A.PatVar n, Smt.SData (s, _) when is_record_sort s -> (n.A.txt, s) :: re
                  | _ -> re)
                re subpats sorts
          | _ -> re
        in
        let p = match br.A.branch_guard with Some g -> (g, false) :: path | None -> path in
        (* Constructor-tag narrowing.  Inside a `Ctor(…) ->` arm a VARIABLE
           scrutinee is known to carry that tag, so we push the synthetic path
           condition `is_Ctor(s)` — an ordinary predicate expression, which
           reaches the solver through the existing [smt_of] translation with no
           new plumbing.  Three guards keep it sound:
             - the scrutinee must be a bare variable (any other expression has
               no stable name to attach the fact to → no fact),
             - the pattern head must be an unambiguous registered constructor,
             - the arm must not REBIND the scrutinee's name: matching `y` with
               `Some(x) ->` says nothing about the fresh `x`, so a narrowing
               recorded against a shadowed name would be a false positive. *)
        let p =
          match subj, br.A.branch_pat with
          | A.EVar s, A.PatCon (ctor, _)
            when arm_ctor ctor.A.txt <> None && not (List.mem s.A.txt binders) ->
            let sp = s.A.span in
            let tester = pattern_tester s ctor.A.txt in
            let links =
              (* Inside a lemma (§4.3): each component bound by name, as a
                 selector of the scrutinee, for stage 2. *)
              match !lemma_walk <> None || !lemma_body
                    || List.exists (fun (_, (_, q, _)) -> March_ast.Bounded_pred.contains q) sc
                    || (Hashtbl.length ghost_fn_names > 0
                        && List.exists (fun (_, (_, q, _)) -> mentions_ghost_fn q) sc),
                    resolve_tested_ctor subj_adt ctor.A.txt, br.A.branch_pat with
              | true, Some (_, k), A.PatCon (_, ps) ->
                List.concat
                  (List.mapi
                     (fun i (q : A.pattern) ->
                       match q with
                       | A.PatVar b when b.A.txt <> s.A.txt ->
                         [ ( A.EApp
                               ( A.EVar { A.txt = Printf.sprintf "%s%s:%d" Reflect_state.link_prefix k i; A.span = sp },
                                 [ A.EVar b; A.EVar { A.txt = s.A.txt; A.span = sp } ],
                                 sp ),
                             false ) ]
                       | _ -> [])
                     ps)
              | _ -> []
            in
            links @ ((tester, false) :: p)
          | _ -> p
        in
        (* List-length narrowing, the arithmetic half of the tag narrowing
           above.  Inside `Cons(h, t) ->` on a variable `xs`, `len(xs) ==
           len(t) + 1` — `len`'s own defining equation, so sound for any
           list — and likewise `Cons(_, Cons(_, r))` gives `len(r) + 2`,
           `Cons(_, Nil)` gives `1`.  This is what `List.nth`'s recursive
           call `nth(t, n - 1)` needs from `n < len(xs)` (gap L2).  The same
           guards as the tester: a bare-variable scrutinee the arm does not
           rebind, and the constructor the built-in `List`'s (a user ADT's
           own `Cons` is not list length).  A wildcard tail gives no
           equation (the tag fact already says `len(xs) > 0`).  [path_shadow]
           retires it if `xs` or the tail binder is rebound inside the arm. *)
        let p =
          match subj, br.A.branch_pat with
          | A.EVar s, (A.PatCon ({ A.txt = "Cons"; _ }, [ _; _ ]) as pat)
            (* The built-in list's `Cons`, by the scrutinee's type. *)
            when resolve_tested_ctor subj_adt "Cons" = Some (adt_sort_name "List", list_cons ())
                 && (not (is_axiom_measure "len"))
                 && not (List.mem s.A.txt binders) ->
            let sp = s.A.span in
            let v x = A.EVar { A.txt = x; A.span = sp } in
            let app f args = A.EApp (v f, args, sp) in
            let lit k = A.ELit (A.LitInt k, sp) in
            let rec tail k (q : A.pattern) =
              match q with
              | A.PatCon ({ A.txt = "Cons"; _ }, [ _; tl ]) -> tail (k + 1) tl
              | A.PatCon ({ A.txt = "Nil"; _ }, []) -> Some (lit k)
              | A.PatVar t when t.A.txt <> s.A.txt -> Some (app "+" [ app "len" [ v t.A.txt ]; lit k ])
              | _ -> None
            in
            (match tail 0 pat with
             | Some rhs -> (app "==" [ app "len" [ v s.A.txt ]; rhs ], false) :: p
             | None -> p)
          | _ -> p
        in
        (* A Bool-literal arm — `match cond do true -> … false -> … end`.
           This is the same branch on the same Bool as an [A.EIf], so it earns
           the same fact, and it is recorded in the same (condition, negated)
           form the [A.EIf] arm below uses: the `true` arm learns the
           scrutinee holds, the `false` arm learns its negation.

           Unlike the constructor narrowing above this needs NO stable name
           for the scrutinee — a path condition is an arbitrary expression, so
           an inline `match a >= b do` works exactly as `if a >= b do` does.
           Gating on the PATTERN being a Bool literal is what keeps it typed:
           only a Bool scrutinee can be matched against `true`/`false`. *)
        let p =
          match br.A.branch_pat with
          | A.PatLit (A.LitBool bv, _) -> (subj, not bv) :: p
          | _ -> p
        in
        (* Arm-order exclusion.  Reaching this arm means every EARLIER arm
           failed to match, so for each of those whose failure is decided purely
           by the tag ([arm_excludes_tag]), the scrutinee is known NOT to carry
           it.  This is what gives the `_` arm of

             match xs do Nil -> Err(…) | _ -> Ok(mean(xs)) end

           the fact `not is_Nil(xs)` — the shape every "safe wrapper" in a
           standard library has, and previously a permanent source of unprovable
           debt.  Same three guards as the positive narrowing above, plus: an
           earlier arm with a guard, or with a refutable sub-pattern, licenses
           nothing, because it can fail with the tag still matching. *)
        let p =
          match subj with
          | A.EVar s when not (List.mem s.A.txt binders) ->
            List.fold_left
              (fun p (prev : A.branch) ->
                match arm_excludes_tag prev with
                | Some ctor when arm_ctor ctor <> None ->
                  (pattern_tester s ctor, true) :: p
                | _ -> p)
              p earlier
          | _ -> p
        in
        (* Arm-order exclusion for Bool-literal arms, the counterpart of the
           tag exclusion above: reaching this arm means every earlier
           `true ->` / `false ->` failed to match, so the scrutinee is known
           NOT to be that literal — which is what gives the `_` arm of
           `match cond do true -> … _ -> … end` the negated guard, exactly as
           an `if`'s else-branch gets it.  An earlier arm carrying a GUARD
           licenses nothing: it can fail with the literal still matching. *)
        let p =
          List.fold_left
            (fun p (prev : A.branch) ->
              match prev.A.branch_pat, prev.A.branch_guard with
              | A.PatLit (A.LitBool bv, _), None -> (subj, bv) :: p
              | _ -> p)
            p earlier
        in
        (* Int-literal arms (review of 8e5c15c48): reaching `3 ->` means the
           scrutinee IS 3, and reaching a later arm past an unguarded `3 ->`
           means it is not — the same facts the Bool-literal arms above
           record, stated as `subj == 3` / its negation.  Then everything the
           walk still cannot state about how this arm is reached (a nested or
           other refutable pattern, a non-variable scrutinee's tag, an earlier
           arm with a guard or a pattern whose failure is not recorded) puts
           the opaque marker in the path ([opaque_path_marker]): no fact, but
           [check_call] then takes no solver model as a definite
           counterexample, since it may be unreachable. *)
        let int_eq (n : int) (sp : A.span) =
          A.EApp (A.EVar { A.txt = "=="; A.span = sp }, [ subj; A.ELit (A.LitInt n, sp) ], sp)
        in
        let p =
          match br.A.branch_pat with
          | A.PatLit (A.LitInt n, sp) -> (int_eq n sp, false) :: p
          | _ -> p
        in
        let p =
          List.fold_left
            (fun p (prev : A.branch) ->
              match prev.A.branch_pat, prev.A.branch_guard with
              | A.PatLit (A.LitInt n, sp), None -> (int_eq n sp, true) :: p
              | _ -> p)
            p earlier
        in
        let subj_var = match subj with A.EVar s -> not (List.mem s.A.txt binders) | _ -> false in
        let stated_here =
          match br.A.branch_pat with
          | A.PatVar _ | A.PatWild _ -> true
          | A.PatLit ((A.LitBool _ | A.LitInt _), _) -> true
          | A.PatTuple (subs, _) -> List.for_all irrefutable_pat subs
          | A.PatCon (ctor, subs) ->
            subj_var && arm_ctor ctor.A.txt <> None && List.for_all irrefutable_pat subs
          | _ -> false
        in
        let excluded_before (prev : A.branch) =
          prev.A.branch_guard = None
          &&
          match prev.A.branch_pat with
          | A.PatLit ((A.LitBool _ | A.LitInt _), _) -> true
          | A.PatCon (ctor, _) ->
            subj_var
            && (match arm_excludes_tag prev with Some c -> c = ctor.A.txt && arm_ctor c <> None | None -> false)
          | _ -> false
        in
        let p =
          if stated_here && List.for_all excluded_before earlier then p else opaque_path_marker :: p
        in
        (* Nested-pattern exclusion over the CURRENT arm's binder.  An earlier
           unguarded arm with the same head and a single nullary refutable
           sub-pattern at index [i] ([arm_excludes_nested]) means that,
           having failed to match there, the scrutinee's field [i] is not
           that nullary constructor — so if THIS arm's own sub-pattern at
           [i] is a bare variable binder, that binder itself carries the
           exclusion.  This is what gives `Cons(_, t)` after `Cons(x, Nil)`
           the fact `not is_Nil(t)`, pushed over the binder rather than the
           scrutinee since [t] is new in this arm and has no path/scope
           identity of its own until here — must therefore run AFTER the
           binder-shadowing above, and is independent of the scrutinee-level
           exclusion above (that one requires a bare-variable SCRUTINEE;
           this one requires a bare-variable SUB-PATTERN). *)
        let p =
          match br.A.branch_pat with
          | A.PatCon (cur, cur_subs) ->
            List.fold_left
              (fun p (prev : A.branch) ->
                match arm_excludes_nested prev with
                | Some (ctor, i, d) when cur.A.txt = ctor ->
                  (match List.nth_opt cur_subs i with
                   | Some (A.PatVar t)
                     when resolve_tested_ctor (tc_adt_at t.A.span) d <> None ->
                     (pattern_tester t d, true) :: p
                   | _ -> p)
                | _ -> p)
              p earlier
          | _ -> p
        in
        (* Element facts: destructuring a container value hands each element
           binder the element refinement as a scope fact (`h` in
           `Cons(h, t)`, `x` in `Some(x)`), and the tail binder the same
           container refinement.  Only a direct `PatVar` sub-pattern gets a
           fact; a deeper pattern has no single name to attach it to.  The
           scrutinee need not be a variable (2026-09-18 plan, Phase 1): the
           facts go to the binders, so `match List.head_opt(xs) do Some(h)`
           works exactly like matching a bound `h_opt`. *)
        let sc, ce, p =
          match br.A.branch_pat with
          | A.PatCon (k, subpats) ->
            (match container_entry_of_expr ctx defs cb ce_outer subj with
             | Some ({ cont = container; slots; _ } as entry)
               when (match ctor_of_adt (adt_sort_name ~arity:(List.length slots) container) k.A.txt with
                     | Some kk -> (match Hashtbl.find_opt ctor_param_fields kk with
                                   | Some roles -> List.length roles = List.length subpats
                                   | None -> false)
                     | None -> false) ->
               let kk = Option.get (ctor_of_adt (adt_sort_name ~arity:(List.length slots) container) k.A.txt) in
               let roles = Hashtbl.find ctor_param_fields kk in
               (* Table-driven (P3 design §2a): a `PatVar` at a [Param i]
                  field takes slot [i] — a refined slot as a scope fact, a
                  nested container as its own env entry — and a `PatVar` at
                  a [Self] field takes the whole entry.  Each relation all of
                  whose slots are bound by [PatVar]s of THIS constructor
                  occurrence (one entry, multi-arg design §2.5) becomes a path
                  fact over those binders (r5). *)
               (* A [Self] binder takes the entry only at a field that hides
                  nothing ([ctor_field_params]): at a permuted or non-parameter
                  self-reference (`N(T(b, a))`) the outer slots are the wrong
                  ones (multi-arg design phase 0). *)
               let fparams = Hashtbl.find_opt ctor_field_params kk in
               let hides fi =
                 match Option.bind fparams (fun fs -> List.nth_opt fs fi) with
                 | Some (_ :: _, _) -> true
                 | _ -> false
               in
               (* A slot naming one of THIS pattern's binders (`Cons(n, _)`
                  under `List({Int | _ < n})`) is about the OUTER `n`; read
                  under the binder it would say `n < n` and prove anything.
                  Such a slot gives no fact (found with phase 4 of the
                  2026-10-18 element-flow follow-ups, whose instantiated
                  entries `below(k)` made it reachable from a call; it was
                  live for a relational parameter's entry before). *)
               let pb = pat_binders br.A.branch_pat in
               let captures_binder (b : string) (q : A.expr) =
                 expr_mentions (List.filter (fun n -> n <> b) pb) q
               in
               let (sc, ce), _ =
               List.fold_left2
                 (fun ((sc, ce), fi) role sub ->
                   (match role, sub with
                   | Param i, A.PatVar v ->
                     (match Option.join (List.nth_opt slots i) with
                      | Some (Refined ((b, q, _) as r)) ->
                        if captures_binder b q then (sc, ce) else ((v.A.txt, r) :: sc, ce)
                      | Some (Container inner) ->
                        if elem_entry_mentions pb inner then (sc, ce) else (sc, (v.A.txt, inner) :: ce)
                      | None -> (sc, ce))
                   | Self, A.PatVar v when not (hides fi) && not (elem_entry_mentions pb entry) ->
                     (sc, (v.A.txt, entry) :: ce)
                   (* A [Within (c, m)] field (leftovers phase E): the
                      binder is a [c] whose slot [k] carries this
                      scrutinee's slot [m.(k)].  Like the [Self] arm, no
                      entry when it mentions one of this pattern's own
                      binders (element-flow phase 4).  1b: a relation whose
                      slots all map through [m] becomes the nested entry's
                      own (remapped); any other is not carried. *)
                   | Within (c, m), A.PatVar v ->
                     let inner = List.map (function Some j -> Option.join (List.nth_opt slots j) | None -> None) m in
                     (* The nested entry carries every relation all of whose
                        slots it holds, remapped onto its own slots; never a
                        path fact over sibling binders. *)
                     let at j = List.find_index (( = ) (Some j)) m in
                     let rels =
                       List.filter_map
                         (fun (r : rel) ->
                           if List.for_all (fun (j, _, _) -> at j <> None) r.rel_args then
                             Some
                               { r with
                                 rel_args =
                                   List.sort compare
                                     (List.map (fun (j, b, s) -> (Option.get (at j), b, s)) r.rel_args) }
                           else None)
                         entry.rels
                     in
                     let inner = normalize_entry { (entry_of_slots c inner) with rels } in
                     if (List.for_all Option.is_none inner.slots && inner.rels = []) || elem_entry_mentions pb inner then (sc, ce)
                     else (sc, (v.A.txt, inner) :: ce)
                   | _ -> (sc, ce)), fi + 1)
                 ((sc, ce), 0) roles subpats
               in
               (* The relations' path facts.  [bound]: slot -> the `PatVar` at
                  its (one, W4) [Param] field.  A relation naming one of this
                  pattern's binders other than its own (an outer name a
                  binder captures) gives nothing, like a slot. *)
               let bound =
                 List.filter_map
                   (fun (role, sub) -> match role, sub with Param j, A.PatVar v -> Some (j, v.A.txt) | _ -> None)
                   (List.combine roles subpats)
               in
               let one j = match List.filter (fun (j', _) -> j' = j) bound with [ (_, v) ] -> Some v | _ -> None in
               List.fold_left
                 (fun (sc, ce, p) (r : rel) ->
                   let vs = List.map (fun (j, b, m) -> (j, b, m, one j)) r.rel_args in
                   let own = List.map (fun (_, b, _) -> b) r.rel_args in
                   if List.exists (fun (_, _, _, v) -> v = None) vs
                      || expr_mentions (List.filter (fun n -> not (List.mem n own)) pb) r.rel_pred
                   then (sc, ce, p)
                   else
                     let sub = List.map (fun (_, b, _, v) -> (b, A.EVar { A.txt = Option.get v; A.span = A.dummy_span })) vs in
                     (* A binder its slot gave no fact still needs its sort. *)
                     let sc =
                       List.fold_left
                         (fun sc (_, _, m, v) ->
                           let v = Option.get v in
                           if List.mem_assoc v sc then sc else (v, ("_", A.ELit (A.LitBool true, A.dummy_span), m)) :: sc)
                         sc vs
                     in
                     (sc, ce, (subst_params sub r.rel_pred, false) :: p))
                 (sc, ce, p) entry.rels
             | _ -> (sc, ce, p))
          | _ -> (sc, ce, p)
        in
        visit ~root errctx defs ctx p lets sc re cb ce br.A.branch_body;
        br :: earlier)
      [] branches
  | A.EIf (c, t, e, _) ->
    go c;
    (* A lemma call in the condition ran before either branch; its warning,
       if any, is given where the `if` ends a statement. *)
    let path = inner_lemma_facts ~root errctx defs ctx ~quiet:true path lets sc re cb ce c @ path in
    go_path ((c, false) :: path) t;
    go_path ((c, true) :: path) e
  | A.ECond (arms, _) ->
    (* A later arm is reached only when every earlier condition failed,
       which is not recorded: the opaque marker (review of 8e5c15c48). *)
    List.iteri
      (fun i (c, b) ->
        go c;
        let path = if i = 0 then path else opaque_path_marker :: path in
        go_path ((c, false) :: path) b)
      arms
  (* A record LITERAL is a construction: its type is the unique record (or
     actor state) with exactly this field set — two types of one shape make
     it ambiguous and the literal is not obliged (fail closed). *)
  | A.ERecord (fields, sp) ->
    let fs = List.map (fun ((n : A.name), v) -> (n.A.txt, v)) fields in
    (match Hashtbl.find_opt !ctor_sigs.by_fields (List.sort compare (List.map fst fs)) with
     | Some ctor ->
       (match Hashtbl.find_opt !ctor_sigs.by_ctor ctor with
        | Some sg ->
          let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
          check_ctor_fields cx ~span:sp ~callee:ctor sg fs ~only:None;
          check_field_elements ~root errctx defs ctx path lets sc re cb ce ~span:sp ~callee:ctor sg fs
            ~only:None
        | None -> ())
     | None -> ());
    List.iter (fun (_, v) -> go v) fields
  (* An UPDATE `{ r with f: e }` of a variable whose record type is known
     ([recenv]) is obliged for the updated fields only; the others keep the
     stored value, reflected as `r.f` through the sort's selector. *)
  | A.ERecordUpdate (r, fields, sp) ->
    (match r with
     | A.EVar { A.txt = x; A.span = xsp } ->
       (match Option.bind (List.assoc_opt x re) ctor_of_sort with
        | Some ctor ->
          (match Hashtbl.find_opt !ctor_sigs.by_ctor ctor with
           | Some sg ->
             let updated = List.map (fun ((n : A.name), v) -> (n.A.txt, v)) fields in
             let fs =
               List.map
                 (fun pn ->
                   match List.assoc_opt pn updated with
                   | Some v -> (pn, v)
                   | None ->
                     (pn, A.EField (A.EVar { A.txt = x; A.span = xsp }, { A.txt = pn; A.span = xsp }, xsp)))
                 sg.param_names
             in
             let cx = cx_of ~root errctx defs ctx path lets sc re cb ce in
             check_ctor_fields cx ~span:sp ~callee:ctor sg fs ~only:(Some (List.map fst updated));
             check_field_elements ~root errctx defs ctx path lets sc re cb ce ~span:sp ~callee:ctor sg
               fs ~only:(Some (List.map fst updated))
           | None -> ())
        | None -> ())
     | _ -> ());
    go r;
    List.iter (fun (_, v) -> go v) fields
  | A.EField (r, _, _) -> go r
  | A.EPipe (a, b, _) -> go a; go b
  | A.EAnnot (e, _, _) | A.ESpawn (e, _) | A.EAssert (e, _) | A.ESigil (_, e, _) | A.ERefineMsg (e, _, _) -> go e
  | A.ERestrict (es, b, _) -> List.iter go es; go b
  | A.EMock (es, h, b, _) -> List.iter go es; go h; go b
  (* Calculations retain per-step hint checking and report labels. *)
  | A.EProof (A.PCalc (e0, steps), sp) ->
    List.iter (fun (st : A.calc_step) -> if st.A.cs_hint <> [] then go (A.EBlock (st.A.cs_hint, sp))) steps;
    Hashtbl.replace proof_results sp (proof_calc ~root errctx defs ctx path lets sc re cb ce e0 steps)
  | A.EProof (A.PReveal _, _) -> ()
  | A.EProof (A.PWithFuel (f, n, body), sp) -> (
    match f with
    | A.EVar { A.txt = fname; _ } ->
      let saved = !Reflect_state.fuel_override in
      Reflect_state.fuel_override := (fname, max 1 (min 8 n)) :: saved;
      Fun.protect ~finally:(fun () -> Reflect_state.fuel_override := saved) (fun () -> go (A.EBlock (body, sp)))
    | _ -> go (A.EBlock (body, sp)))
  | A.ESend (a, b, _) -> go a; go b
  | A.ELetQ (p, e1, e2, _) | A.ELetStar (p, e1, e2, _) ->
    go e1;
    (* `let? p = e1` (and `let* p = e1`, same shape) binds p's names in the
       Ok payload / flat_map callback before continuing into e2 — a binding
       construct exactly like ELet/ELam/EMatch, so it must shadow any
       same-named outer refined local before e2 is visited. *)
    let binders = pat_binders p in
    let sc_outer = sc in
    let sc = scope_shadow sc binders in
    let re = recenv_shadow re binders in
    let cb = cb_shadow cb binders in
    let ctx = local_shadow ~spans:(pat_binder_spans p) ctx binders in
    visit ~root errctx defs ctx (rebind_opaque path lets sc_outer binders) (launder_shadow lets binders)
      sc re cb (cont_shadow ce binders) e2
  | A.EDbg (Some e, _) -> go e
  | A.ELit _ | A.EVar _ | A.EHole _ | A.EResultRef _ | A.EDbg (None, _) -> ()

(* A block-level `fn n(ps) : ret do body end`, reached from [visit]'s [EBlock]
   walk with [rest] = the statements that follow it in the same block.  Does
   for a local function what [visit_fn] does for a top-level one, and returns
   the [cbenv] entry that obliges every later `n(...)` in the block ([None]
   when the local carries no contract at all).

   Three things are decided here, in this order:

   · ESCAPE.  A call reaches the local's contract only as a direct `n(...)`
     (through the [cbenv] entry).  If [n] occurs any other way in its own body
     or in [rest] — passed to `apply`, returned, aliased — some call is not
     obliged, and assuming the parameter refinements inside the body would be
     the assume-without-check phase 0 removed.  So the body walks with them
     stripped exactly then, and assumes them otherwise: every route to a call
     is obliged.  Phase 2's pass-site subtyping check is what will make the
     escaping case safe to assume too.

   · RETURN.  A return refinement is VERIFIED against the body's tails by
     [check_fn_post_verdict], never assumed; it is checked against the
     declared parameters only when those are obliged everywhere (the
     non-escaping case) and against the stripped ones otherwise, mirroring
     the escape rule.  The signature carries [ret] only on a PROVED verdict,
     the same gate [gate_unverified_posts] applies to the named-function
     table, so a caller can never lean on a postcondition the definition did
     not establish.  (Propagating that fact to a caller's scope goes through
     [postcond_of], which resolves by NAME in [defs]; a local's proved return
     is therefore honest but not yet consumed downstream.)

   · RECURSION.  The body sees its own entry in [cbenv], so `n(n - 2)` inside
     is obliged like any other call. *)
and visit_local_fn ~root errctx defs (ctx : rctx) (path : (A.expr * bool) list)
    (lets : launder) (sc : scope) (re : recenv) (cb : cbenv) (ce : contenv) ~(rest : A.expr list)
    (n : A.name) (ps : A.param list) (ret_ty : A.ty option) (body : A.expr) (sp : A.span)
  : fn_sig option =
  with_no_ret_demand @@ fun () ->
  let fd = local_fn_def n ps ret_ty body sp in
  let sg = sig_of_fn fd in
  (* Passing the local to a callee whose declared domain the pass-site check
     obliges is not an escape — see [name_escapes] and [pass_site_obligation],
     which must agree on exactly which pass sites those are. *)
  let pass_checked callee i =
    match callee_sig ctx defs cb callee with
    | Some csg -> pass_site_obligation csg i sg ~span:sp <> None
    | None -> false
  in
  let escapes = List.exists (name_escapes ~pass_checked n.A.txt) (body :: rest) in
  let proved =
    match ret_ty with
    | Some (A.TyRefine _) when not !calls_only_walk ->
      (* A scalar return tail gets phase 2's scalar demand hook
         ([Refine_post.tail_demand]), as a top-level function's does: the
         hook's env is the local's own parameters (stripped when it
         escapes), and the local's name, its siblings and the enclosing
         function's parameters are locals for name resolution ([ctx]), so a
         tail call to one of them never resolves to a same-named global.  A
         captured variable is in no env there, so it only ever loses a
         proof. *)
      with_tail_demand (!tail_demand_of ~root (local_shadow ctx [ n.A.txt ]) defs) (fun () ->
          with_post_lookup (postcond_of ~cb ctx defs) (fun () ->
              check_fn_post_verdict ~root errctx (if escapes then strip_param_refinements fd else fd)))
    | _ -> false
  in
  let sg = if proved then sg else { sg with ret = None; ret_sort = None } in
  let entry = entry_of_sig sg in
  let names = n.A.txt :: List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
  let sc = scope_shadow sc [ n.A.txt ] in
  let re = recenv_shadow re [ n.A.txt ] in
  let cb =
    match entry with
    | Some sg -> (n.A.txt, sg) :: cb_shadow cb [ n.A.txt ]
    | None -> cb_shadow cb [ n.A.txt ]
  in
  let ctx = local_shadow ~spans:(param_spans ps) ctx names in
  let assumed = if escapes then strip_params_refinements ps else ps in
  let path = rebind_opaque path lets sc names @ params_field_facts ~span:sp ps in
  let lets = launder_shadow lets names in
  let sc = List.fold_left scope_add_param sc assumed in
  let re = List.fold_left recenv_add_param re ps in
  let cb = List.fold_left cb_add_param cb ps in
  (* The escape rule covers a parameter's ELEMENT refinement too
     (`ys : List({Int | _ > 0})`): when the local escapes, a call through an
     alias is not obliged on its arguments, so the body may not assume the
     elements either.  The names are still bound (an outer entry they shadow
     is retired), with no entry of their own. *)
  let ce =
    cont_add_params ce
      (if escapes then List.map (fun (p : A.param) -> { p with A.param_ty = None }) ps else ps)
  in
  (match (if !calls_only_walk then None else ret_elems_of_ty ret_ty) with
   | None -> visit ~root errctx defs ctx path lets sc re cb ce body
   | Some er ->
     (* A declared CONTAINER return (design 2026-10-18 element-flow
        follow-ups, phase 3, §5): every tail is an element obligation,
        checked in the walk with the facts in scope there and, if the walk
        never reached it, afterwards in the body's env — [visit_fn]'s rule.
        The tails are checked under exactly the parameter facts every call
        establishes ([assumed], the escape rule above; G3-1).

        The verdict is the local's OWN cell, never [last_elem_return_proved]
        (the enclosing top-level function's, read by [gate_elem_returns]):
        sharing it would let a local whose tails prove reset the flag after
        an earlier failing tail of the enclosing function and admit that
        function falsely (G3-2, row l5).  The enclosing function's self-calls
        inside the local still clear the global cell ([check_arg_elements]).

        On a proved verdict the signature the block puts into [cbenv] lends
        its entry to the later calls ([declared_elem_return], by physical
        identity): only an entry closed or relational over the local's own
        parameters (read at each call's actuals since phase 4; one naming a
        captured variable is not a fact at a call site, G3-5), and never one that
        names the enclosing function's abstract refinements (G3-4).  No
        self-call hypothesis (G3-3): the signature is registered only after
        the walk, so a recursive call inside the body carries nothing, and an
        unproved element argument at that self-call clears the verdict
        ([local_elem_self], the induction gate). *)
     let label = Printf.sprintf "return of %s" n.A.txt in
     let pnames = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
     (* One walk of the body with its tails armed, into [errctx], under the
        self-call hypothesis [hyp] ([local_elem_hyp]); its verdict. *)
     let walk errctx hyp =
       let verdict = ref true in
       let ts = elem_return_tails errctx ~label ~fname:n.A.txt ~span:sp ~verdict ~pnames path body er in
       let remaining = ref (List.map (fun (_, t, _) -> t) ts) in
       let saved_self = !local_elem_self and saved_hyp = !local_elem_hyp in
       ret_elem_demand := Some (label, er, sp, remaining, verdict);
       local_elem_self := Some (sg, verdict);
       local_elem_hyp := hyp;
       Fun.protect
         ~finally:(fun () ->
           ret_elem_demand := None;
           local_elem_self := saved_self;
           local_elem_hyp := saved_hyp)
         (fun () ->
           visit ~root errctx defs ctx path lets sc re cb ce body;
           check_leftover_tails ~root errctx defs ctx lets sc re cb ce ~label ~fname:n.A.txt ~span:sp
             ~verdict er ts remaining);
       !verdict
     in
     (* O1 (2026-10-24): a RECURSIVE local gets the structural self-call
        hypothesis ([local_elem_hyp]) — the top-level rule, scoped to this
        signature — for an entry it could lend at all (the registration
        test below), when the local declares no abstract refinement of its
        own.  The hypothesis is gated as a top-level function's is: a
        scratch walk under it (fresh error context, scratch ledger, every
        verdict cell restored) must prove the return first; only then is
        the recorded walk made under it.  Otherwise the walk is the
        pre-O1 one, and a self-call tail carries nothing. *)
     let lendable (e : entry) =
       (entry_is_closed e || entry_movable ~formals:pnames e) && not (entry_mentions !current_abstracts e)
     in
     let hyp =
       match er with
       | Single e
         when lendable e
              && Refine_abstract.names ~is_known:known_predicate_fn fd = []
              && Refine_scope.expr_mentions_free n.A.txt body ->
         let rebound = ambiguous_names pnames body in
         let sets =
           List.map
             (fun pn ->
               let set = structural_subvars ~params:pnames pn body in
               List.iter (Hashtbl.remove set) rebound;
               set)
             pnames
         in
         let gate_hyp = Some (sg, sets, e, pnames, n.A.span) in
         let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
         let saved_last = !last_elem_return_proved and saved_locals = !local_elem_ret_proved in
         let proved =
           Fun.protect
             ~finally:(fun () ->
               strict_verified := saved_strict;
               unverified_hinted := saved_hinted;
               last_elem_return_proved := saved_last;
               local_elem_ret_proved := saved_locals)
             (fun () ->
               with_proof_scratch @@ fun () ->
               Obligation.with_scratch (fun () ->
                   strict_verified := false;
                   walk (Err.create ()) gate_hyp))
         in
         if proved then gate_hyp else None
       | _ -> None
     in
     let verdict = ref (walk errctx hyp) in
     (* A TUPLE return (leftovers phase C) is checked the same way, tail by
        tail through [check_ret_shape], but lends nothing:
        [declared_tuple_return] never reads a [cbenv] entry, and a local's
        tuple lending is not built (conservative). *)
     (* Since phase 4 an entry relational over the local's OWN parameters is
        registered too, and read at each call's actuals; one naming a
        captured variable is [Unusable] over them and still lends nothing
        (G3-5). *)
     (match er with
      | Single e when !verdict && lendable e ->
        local_elem_ret_proved := sg :: !local_elem_ret_proved
      | _ -> ()));
  entry

(* A lambda's body.  [assume] says whether its own parameter refinements may
   be admitted to scope: true only from a caller that has established every
   call through this lambda is obliged (an inline argument at a covered pass
   site — [visit]'s [EApp] arm), false for a lambda in any other position
   (phase 0's rule).  A `let`-bound lambda never reaches here: the [EBlock]
   walk routes it through [visit_local_fn]. *)
and visit_lambda ~root errctx defs (ctx : rctx) (path : (A.expr * bool) list)
    (lets : launder) (sc : scope) (re : recenv) (cb : cbenv) (ce : contenv) ~(assume : bool)
    (ps : A.param list) (body : A.expr) : unit =
  with_no_ret_demand @@ fun () ->
  let names = List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps in
  let ctx = local_shadow ~spans:(param_spans ps) ctx names in
  let assumed = if assume then ps else strip_params_refinements ps in
  let span = match body with A.EVar n -> n.A.span | _ -> A.dummy_span in
  let path = rebind_opaque path lets sc names @ params_field_facts ~span ps in
  visit ~root errctx defs ctx path (launder_shadow lets names)
    (List.fold_left scope_add_param sc assumed)
    (List.fold_left recenv_add_param re ps)
    (List.fold_left cb_add_param cb ps)
    (cont_add_params ce ps)
    body

(* =================================================================
   §20 Refinement-placement warnings
   ================================================================= *)

(* Render a dotted MODULE path (`List.length`, `M.N.f`, …) back to a string, or
   [None] for anything else.  Mirrors [desugar_expr]'s [flatten_module_path]
   (`lib/desugar/desugar.ml`) exactly, which is the ground truth for what the
   parser produces for a dotted reference: an uppercase module segment parses
   as a zero-arg `A.ECon`, and the chain BOTTOMS OUT there.

   A bare `A.EVar` receiver is deliberately NOT accepted. `c.cb(1)` is a record
   FIELD call on a value, not a qualified call on a module; flattening it would
   report it as "a qualified call" and suggest the field name as a "bare
   spelling", both of which are false. It enforces nothing either way (`smt_of`
   has no arm for an applied field access), but a wrong explanation costs more
   than silence here. *)
let rec qualified_name (e : A.expr) : string option =
  match e with
  | A.ECon (mod_name, [], _) -> Some mod_name.A.txt
  | A.EField (r, { A.txt = n; _ }, _) ->
    Option.map (fun base -> base ^ "." ^ n) (qualified_name r)
  | _ -> None

(* The bare measure a QUALIFIED spelling should be rewritten to, independent of
   whether that alias is currently withdrawn.

   Deliberately NOT [measure_alias]: that function is gated on the
   stdlib-ownership refs ([list_length_is_stdlib] &c), so it answers "does this
   spelling alias `len` right now". The question here is the different one
   "what should the author write instead", whose answer is `len` either way —
   a withdrawn alias is a separate problem with its own attribution machinery
   ([withdrawals]), not a reason to send the author somewhere else.

   Deriving the suggestion from the last dotted segment instead — the obvious
   shortcut — hands back `length`, which is not predicate vocabulary: following
   that advice merely swaps this warning for the unknown-name one, and the
   contract still enforces nothing. *)
let qualified_measure_spelling (qname : string) : string option =
  match qname with
  | "List.length" | "String.byte_size" -> Some "len"
  | "Array.length" -> Some "pvec_length"
  | _ -> None

(* ── Predicate-vocabulary warning ──────────────────────────────────────────
   A refinement predicate that calls a name [known_predicate_fn] does not
   recognize is never reflected into an SMT query — the definite-failure
   stance simply skips it, so the contract silently enforces nothing.  This
   walk finds every `{T | pred}` in the module (parameter, return, and local
   `let`-binding refinements — anywhere `A.TyRefine` can appear) and warns
   once per unrecognized applied name.

   Must run AFTER [registered_measures] is populated (see [check_module]):
   otherwise every user `@[measure]` looks unrecognized and warns spuriously.

   [warn_qualified_call] is the shared remedy-builder for an unresolved
   dotted spelling [qname], reached whether it arrives as an un-flattened
   `EField` chain or as a dotted `EVar` [Desugar.desugar_ty] already
   flattened but that still failed [known_predicate_fn] (alias withdrawn, or
   simply not a recognized qualified spelling). *)
let warn_qualified_call (errctx : Err.ctx) ~(span : A.span) (qname : string) : unit =
  let remedy =
    match qualified_measure_spelling qname with
    | Some bare -> Printf.sprintf " Use the bare spelling `%s` instead." bare
    | None ->
      " A predicate can only call the bare measure vocabulary — `len`, or an \
       `@[measure]` function by its bare name."
  in
  Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
    (Printf.sprintf
       "`%s` is a qualified call inside a refinement predicate. This spelling is \
        never reflected here, so the refinement enforces nothing.%s"
       qname remedy)

(* A function declared directly in a module enclosing a predicate, innermost
   module first: what a bare name in that predicate would denote in program
   code ([warn_predicate_decls] collects them). *)
type scope_fn = { sf_name : string; sf_qualified : string; sf_span : A.span }

(* Reflection design F21 (todo 2026-10-29-predicate-vocabulary-shadows-user-
   functions): in a predicate, `len`, `elts`, `keys` and `is_<Ctor>` keep their
   built-in meaning even where the program's own function of that name is in
   scope.  The verdict is unchanged; this says which meaning was taken.  Only
   for a user's function: the stdlib declares `Map.keys` beside predicates
   that mean the built-in on purpose. *)
let vocabulary_shadow (in_scope : scope_fn list) (f : string) : (scope_fn * string) option =
  let meaning =
    match f with
    | "len" -> Some "length measure"
    | "elts" -> Some "set of elements"
    | "keys" -> Some "set of keys"
    | _ when ctor_of_tester f <> None -> Some "constructor test"
    | _ -> None
  in
  match meaning with
  | None -> None
  | Some what ->
    let user_file file = not (March_typecheck.Typecheck_builtins.file_is_stdlib file) in
    List.find_opt (fun sf -> sf.sf_name = f && user_file sf.sf_span.A.file) in_scope
    |> Option.map (fun sf -> (sf, what))

let warn_predicate_expr ?(abstract_refs : string list = []) ?(in_scope : scope_fn list = [])
    (errctx : Err.ctx) (e : A.expr) : unit =
  (* A name this signature declares as an abstract refinement
     (specs/2026-09-20-abstract-refinements-design.md §1) is NOT unknown
     vocabulary: it is checked by [Refine_abstract.check], which reports its
     own errors.  Warning here as well would tell the author to annotate `p`
     `@[measure]`, which is exactly what it must not be. *)
  (* The division warning fires precisely where the reflector would refuse:
     a non-literal, not-syntactically-positive divisor in a predicate whose
     TOP is not Boolean-shaped ([Refine_scope.division_reflects]). *)
  let top = e in
  let rec go (e : A.expr) =
    match e with
    | A.EApp (A.EVar { A.txt = "/" | "%"; _ }, ([ _; d ] as args), span) ->
      if not (division_reflects ~vocab:true ~top d) then
        Option.iter
          (fun why ->
            Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
              (Printf.sprintf "This refinement is not checked: %s." why))
          (division_outside_fragment_hint e);
      List.iter go args
    | A.EApp (A.EVar { A.txt = f; _ }, args, span)
      when List.mem f set_vocabulary && not (set_app_well_formed f args) ->
      (* A set-vocabulary name applied in some other shape: most likely the
         program's own function of that name.  It is not a set operation, so
         it translates to nothing (see [set_app_well_formed]). *)
      Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
        (Printf.sprintf
           "`%s` is set vocabulary in a refinement predicate, but this is not a well-formed \
            set operation (`member(x, s)`, `union(a, b)`, `inter(a, b)`, `diff(a, b)`, \
            `subset(a, b)`, `singleton(x)`, `elts(xs)`, `keys(m)`), so this refinement is \
            not checked. A predicate cannot call a program function of that name."
           f);
      List.iter go args
    | A.EApp (A.EVar { A.txt = f; _ }, _, span) when vocabulary_shadow in_scope f <> None ->
      let sf, what = Option.get (vocabulary_shadow in_scope f) in
      Err.warning ~code:Err.Code.predicate_vocabulary_shadowed errctx ~span
        (Printf.sprintf
           "In a refinement predicate `%s` means the built-in %s, not your function `%s` \
            (line %d): a predicate cannot call a function whose name is predicate vocabulary. \
            Rename your function to use it in a predicate."
           f what sf.sf_qualified sf.sf_span.A.start_line);
      (match e with A.EApp (_, args, _) -> List.iter go args | _ -> ())
    | A.EApp (A.EVar { A.txt = f; _ }, args, span) ->
      (* A call reflection resolved at this site (by span, so a qualified
         `Inner.dbl` too) is checked: no "unchecked" warning of any kind. *)
      let resolved = !Reflect_state.active && Reflect_state.resolve_site span <> None in
      let decl_span = Option.map (fun sf -> sf.sf_span) (List.find_opt (fun sf -> sf.sf_name = f) in_scope) in
      if (not resolved) && (not (known_predicate_fn f)) && not (List.mem f abstract_refs) then begin
        if String.contains f '.' then
          (* [Desugar.desugar_ty] (Task 8) now flattens a MODULE-PATH call head
             (`List.length(_)`) in predicate position into this dotted `EVar`
             the SAME way ordinary call heads are flattened — so a live alias
             is already reflected by the time [known_predicate_fn] is
             consulted, and this branch is reached ONLY when the alias is
             unavailable (withdrawn by a competing binding, or simply not a
             recognized qualified spelling at all).  Route it through the
             SAME remedy as an unresolved qualified call so a withdrawn
             `List.length` still points at `len`, instead of degrading to the
             generic "not a measure" message below. *)
          warn_qualified_call errctx ~span f
        else
          match Hashtbl.find_opt const_fn_rejected f with
          | Some why when args = [] ->
            (* A zero-argument function that did not qualify as a constant.
               `@[measure]` is the WRONG remedy here — the shape gate rejects
               it — so say what would actually make the call reflect. *)
            Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
              (Printf.sprintf
                 "`%s()` is a zero-argument function, but it cannot be used as a constant in \
                  this refinement predicate, so the refinement is not checked: its body %s. \
                  A predicate can call a zero-argument function only when its body folds to \
                  an Int or Bool literal."
                 f why)
          (* Reflection (§2.4): a reflected function IS predicate
             vocabulary; one that exists but is not reflected names its
             first blocker, which is what the user can act on. *)
          | _ when !Reflect_state.active && Reflect_state.resolve_site span <> None -> ()
          | _ when !Reflect_state.active && Hashtbl.mem Reflect_state.blocked_by_name f ->
            let why, at = Hashtbl.find Reflect_state.blocked_by_name f in
            Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
              (Printf.sprintf
                 "`%s` is not reflected, so this refinement is not checked: it %s (line %d).\n\
                  note: a function is usable in a predicate when it terminates, has no effects, \
                  cannot fail, and calls only such functions."
                 f why at.A.start_line)
          | _ when conflated_param_type ?decl_span f <> None ->
            (* The function is reflectable, but one of its parameter types
               shares its short name with another declaration (often a
               stdlib one): the logic cannot tell the two apart, so it uses
               neither.  Say so, rather than "not a measure". *)
            let ty, paths = Option.get (conflated_param_type ?decl_span f) in
            Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
              (Printf.sprintf
                 "`%s` cannot be used in this refinement predicate, so the refinement is not \
                  checked: its parameter type `%s` has the same name as a type declared in %s, \
                  and the checker cannot tell them apart. Rename your type."
                 f ty
                 (String.concat " and " (List.map (fun p -> if p = "" then "your module" else "`" ^ p ^ "`") paths)))
          | _ ->
            Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
              (Printf.sprintf
                 "`%s` is not a measure or known predicate, so this refinement is not checked. \
                  Annotate the function `@[measure]`, or use a supported predicate."
                 f)
      end;
      List.iter go args
    (* A qualified call in call position that ISN'T already flattened to a
       dotted `EVar` by [Desugar.desugar_ty] — e.g. a receiver that is itself
       a call (`f(x).g(y)`), which [Desugar.flatten_pred_quals] deliberately
       does not rewrite (mirrors [Desugar.desugar_expr]'s own `EField` arm,
       which only flattens a chain bottoming out at a bare module `ECon`). *)
    | A.EApp ((A.EField _ as fhd), args, span) ->
      (match qualified_name fhd with
       | Some qname -> warn_qualified_call errctx ~span qname
       | None -> ());
      go fhd;
      List.iter go args
    | A.EIf (c, t, f, _) -> go c; go t; go f
    | A.EApp (f, args, _) -> go f; List.iter go args
    | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) -> List.iter go es
    | A.EAnnot (e, _, _) -> go e
    (* A function's name as a value (a lemma's theorem) that got no constant:
       the function that would have to be reflected says why it is not. *)
    | A.EVar { A.txt = x; span } when !Reflect_state.active && Hashtbl.mem Reflect_state.fn_value_refused span -> (
      let f = Hashtbl.find Reflect_state.fn_value_refused span in
      match Hashtbl.find_opt Reflect_state.blocked_by_name f with
      | Some (why, at) ->
        Err.warning ~code:Err.Code.refinement_unchecked errctx ~span
          (Printf.sprintf
             "`%s` is not reflected, so this refinement is not checked: it %s (line %d).\n\
              note: a function's name can stand for the function in a lemma when the function is \
              usable in a predicate, or only curries one that is (`fn %s(a) do fn b -> f(a, b) end`)."
             f why at.A.start_line x)
      | None -> ())
    | A.ELit _ | A.EVar _ -> ()
    | _ -> ()
  in
  go e

let rec warn_predicate_ty ?(abstract_refs : string list = []) ?(in_scope : scope_fn list = [])
    (errctx : Err.ctx) (t : A.ty) : unit =
  let go = warn_predicate_ty ~abstract_refs ~in_scope errctx in
  match t with
  | A.TyRefine (base, binder, pred) ->
    go base;
    warn_predicate_expr ~abstract_refs ~in_scope errctx pred;
    (* Reflection §3.5: `==` in a predicate is structural (logical) equality,
       whatever the type's `Eq` says.  At a type with a hand-written `Eq` that
       differs from what the program's `==` runs, so say so.  No verdict
       changes. *)
    let rec head (t : A.ty) =
      match t with
      | A.TyRefine (b, _, _) | A.TyLinear (_, b) | A.TyScoped b | A.TyNeeds (b, _) -> head b
      | A.TyCon (n, _) -> Some (Refine_term.bare n.A.txt)
      | _ -> None
    in
    let bn = match binder with Some b -> b.A.txt | None -> "_" in
    let operand_type (e : A.expr) =
      match e with
      | A.EVar { A.txt; _ } when txt = bn || txt = "_" -> head base
      | A.ECon (c, _, _) -> (
        match sort_of_ctor c.A.txt with
        | Some adt ->
          Hashtbl.fold
            (fun k () acc -> if acc = None && adt_sort_name k = adt then Some k else acc)
            Reflect_state.hand_eq None
        | None -> None)
      | _ -> None
    in
    iter_all
      (function
        | A.EApp (A.EVar { A.txt = "==" | "!="; _ }, [ x; y ], span) -> (
          match List.find_map (fun e -> match operand_type e with Some t when Hashtbl.mem Reflect_state.hand_eq t -> Some t | _ -> None) [ x; y ] with
          | Some t ->
            Err.warning ~code:Err.Code.predicate_eq_structural errctx ~span
              (Printf.sprintf
                 "`==` in a refinement means structural equality; `%s` has a hand-written `Eq`, \
                  which this predicate does not use."
                 t)
          | None -> ())
        | _ -> ())
      pred
  | A.TyCon (_, args) ->
    (* A concrete relation that is not well-formed (W2/W4, multi-arg design
       §1.4) is warned here, at its declaration, and is then treated as not
       written ([Refine_scope.elem_app] drops it). *)
    List.iter
      (fun (span, msg) -> Err.warning ~code:Err.Code.refinement_unchecked errctx ~span msg)
      (relation_issues t);
    List.iter go args
  | A.TyArrow (a, b) -> go a; go b
  | A.TyTuple ts -> List.iter go ts
  | A.TyRecord fs -> List.iter (fun (_, t) -> go t) fs
  | A.TyLinear (_, t) | A.TyScoped t | A.TyNeeds (t, _) -> go t
  | A.TyChan _ | A.TyVar _ | A.TyNat _ | A.TyNatOp _ -> ()

(* ── The single-element-type rule (strengthening design §2.4) ─────────────
   A set holds elements of ONE type.  A set predicate whose operands have
   known, different element types — `member("a", elts(ints))`, `elts(xs) ==
   keys(m)` over a `List(Int)` and a `Map(String, _)` — is an error at the
   predicate: it is ill-typed, not merely unprovable, and before this rule it
   was a silent sort-conflict skip.  Element types are read syntactically from
   declared types only; anything not known that way (an unannotated
   parameter, a type variable, a record field, `empty`) is never an error. *)

(* A declared type as a comparable key, refinements stripped; [None] when it
   mentions a type variable or a shape this rule does not compare. *)
let rec elem_ty_key (t : A.ty) : string option =
  match t with
  | A.TyRefine (base, _, _) | A.TyLinear (_, base) | A.TyScoped base | A.TyNeeds (base, _) -> elem_ty_key base
  | A.TyCon ({ A.txt; _ }, []) -> Some txt
  | A.TyCon ({ A.txt; _ }, args) ->
    let keys = List.map elem_ty_key args in
    if List.for_all Option.is_some keys then
      Some (txt ^ "(" ^ String.concat ", " (List.map Option.get keys) ^ ")")
    else None
  | A.TyTuple ts ->
    let keys = List.map elem_ty_key ts in
    if List.for_all Option.is_some keys then
      Some ("(" ^ String.concat ", " (List.map Option.get keys) ^ ")")
    else None
  | A.TyVar _ | A.TyArrow _ | A.TyRecord _ | A.TyNat _ | A.TyNatOp _ | A.TyChan _ -> None

let rec strip_refine_ty (t : A.ty) : A.ty =
  match t with A.TyRefine (base, _, _) | A.TyLinear (_, base) -> strip_refine_ty base | _ -> t

(* [env]: variable -> declared type.  [set_fns]: function -> element type of
   its declared `Set(T)` result. *)
let set_element_type_errors ~(env : (string * A.ty) list) ~(set_fns : (string * A.ty) list)
    (pred : A.expr) : (A.span * string) list =
  let errors = ref [] in
  let scalar_ty (e : A.expr) : A.ty option =
    match e with
    | A.ELit (A.LitInt _, sp) -> Some (A.TyCon ({ A.txt = "Int"; span = sp }, []))
    | A.ELit (A.LitString _, sp) -> Some (A.TyCon ({ A.txt = "String"; span = sp }, []))
    | A.ELit (A.LitBool _, sp) -> Some (A.TyCon ({ A.txt = "Bool"; span = sp }, []))
    | A.ELit (A.LitFloat _, sp) -> Some (A.TyCon ({ A.txt = "Float"; span = sp }, []))
    | A.EVar { A.txt; _ } -> Option.map strip_refine_ty (List.assoc_opt txt env)
    | _ -> None
  in
  let rec set_elem (e : A.expr) : A.ty option =
    match e with
    | A.EAnnot (inner, _, _) -> set_elem inner
    | A.EApp (A.EVar { A.txt = "elts"; _ }, [ x ], _) ->
      (match Option.map strip_refine_ty (scalar_ty x) with
       | Some (A.TyCon ({ A.txt = ("List" | "Set"); _ }, [ t ])) -> Some t
       | _ -> None)
    | A.EApp (A.EVar { A.txt = "keys"; _ }, [ x ], _) ->
      (match Option.map strip_refine_ty (scalar_ty x) with
       | Some (A.TyCon ({ A.txt = "Map"; _ }, [ k; _ ])) -> Some k
       | _ -> None)
    | A.EApp (A.EVar { A.txt = "singleton"; _ }, [ x ], _) -> scalar_ty x
    | A.EApp (A.EVar { A.txt = ("union" | "inter" | "diff"); _ }, [ a; b ], _) ->
      (match set_elem a with Some t -> Some t | None -> set_elem b)
    | A.EApp (A.EVar { A.txt = f; _ }, [ _ ], _) -> List.assoc_opt f set_fns
    | _ -> None
  in
  let rec show (e : A.expr) =
    match e with
    | A.ELit (A.LitString s, _) -> Printf.sprintf "\"%s\"" s
    | A.ELit (A.LitInt n, _) -> string_of_int n
    | A.ELit (A.LitBool b, _) -> string_of_bool b
    | A.EVar { A.txt; _ } -> txt
    | A.EAnnot (inner, _, _) -> show inner
    | A.EApp (A.EVar { A.txt; _ }, args, _) when List.length args <= 2 ->
      txt ^ "(" ^ String.concat ", " (List.map show args) ^ ")"
    | _ -> "…"
  in
  let clash ~span (a : string) (ta : A.ty option) (b : string) (tb : A.ty option) =
    match Option.bind ta elem_ty_key, Option.bind tb elem_ty_key with
    | Some ka, Some kb when ka <> kb ->
      errors :=
        ( span,
          Printf.sprintf
            "this set predicate mixes element types: %s is `%s` but %s is `%s`. A set holds \
             one element type, so this refinement is ill-typed."
            a ka b kb )
        :: !errors
    | _ -> ()
  in
  let elems_of e = Printf.sprintf "the element type of `%s`" (show e) in
  let rec go (e : A.expr) =
    (match e with
     | A.EApp (A.EVar { A.txt = "member"; _ }, [ x; st ], span) ->
       clash ~span (elems_of st) (set_elem st) (Printf.sprintf "the type of `%s`" (show x)) (scalar_ty x)
     | A.EApp (A.EVar { A.txt = ("union" | "inter" | "diff" | "subset" | "==" | "!="); _ }, [ a; b ], span)
       ->
       clash ~span (elems_of a) (set_elem a) (elems_of b) (set_elem b)
     | _ -> ());
    match e with
    | A.EIf (c, t, f, _) -> go c; go t; go f
    | A.EApp (f, args, _) -> go f; List.iter go args
    | A.ETuple (es, _) | A.ECon (_, es, _) | A.EAtom (_, es, _) -> List.iter go es
    | A.EAnnot (x, _, _) -> go x
    | _ -> ()
  in
  go pred;
  List.rev !errors

(* Every refinement in [fd]'s signature, checked against the parameters'
   declared types; a refinement's binder (`_` or its name) is its base type. *)
let check_set_element_types (errctx : Err.ctx) ~(set_fns : (string * A.ty) list) (fd : A.fn_def) : unit =
  (* [Err.error] drops an identical re-report, so a refinement shared by
     several clauses is reported once. *)
  let report (span, msg) = Err.error ~code:Err.Code.set_refinement_type errctx ~span msg in
  List.iter
    (fun (c : A.fn_clause) ->
      let params =
        List.filter_map
          (function
            | A.FPNamed p | A.FPDefault (p, _) ->
              Option.map (fun t -> (p.A.param_name.A.txt, t)) p.A.param_ty
            | A.FPPat _ -> None)
          c.A.fc_params
      in
      let env0 = List.map (fun (n, t) -> (n, strip_refine_ty t)) params in
      let check_ty (t : A.ty) =
        match t with
        | A.TyRefine (base, binder, pred) ->
          let b = match binder with Some n -> n.A.txt | None -> "_" in
          let env = (b, strip_refine_ty base) :: ("_", strip_refine_ty base) :: env0 in
          List.iter report (set_element_type_errors ~env ~set_fns pred)
        | _ -> ()
      in
      List.iter (fun (_, t) -> check_ty t) params;
      Option.iter check_ty fd.A.fn_ret_ty)
    fd.A.fn_clauses

(* ── Interface-signature refinement warning ────────────────────────────────
   A refinement written in an `interface` method signature (`A.method_decl`'s
   [md_ty]) is inert.  NOTHING in this pass reads [md_ty]: [visit_decl]'s
   `DInterface` arm descends only into [md_default], and the two other walks
   that touch [iface_methods] ([stdlib_member_defs_ok], [bare_builtin_undefined])
   read method NAMES only.  Nor does the front end carry it anywhere:
   [Desugar.inject_defaults] synthesises a default method's `fn_def` with
   `fn_ret_ty = None` and parameters taken from the default LAMBDA (which
   carries no `param_ty`), so even the one place an interface signature turns
   into code drops the predicate on the floor.

   So it obliges no call site AND lets no body assume anything — a missing
   check, not an unsound one.  The defect is that it is silent: it parses,
   typechecks, and reads exactly like a working contract.

   The remedy is deliberately stated for BOTH positions, because they are
   enforced under different conditions and naming only the parameter one would
   be wrong advice for a return refinement:
     · a RETURN refinement on an `impl` method is always checked — [visit_fn]
       calls [check_fn_post] unconditionally;
     · a PARAMETER refinement is enforced only when [adoptable_impl_methods]
       adopts the method name (exactly one `impl` defines it and no top-level
       `fn` owns it); otherwise [visit_decl] walks the body with the parameter
       refinements STRIPPED and no caller is obliged.
   Saying "put it on the impl parameter" flatly would send an author with an
   ambiguous method name from one silent no-op to another.

   The caller has already established [ty_has_refinement m.md_ty] and branches
   on it.  [strict] is the module's own `cap verified` status — NOT read from
   the [strict_verified] ref, which by the time [warn_predicate_decls] runs
   has already been restored by [visit_decls]'s [Fun.protect] (it is scoped to
   the walk, and this vocabulary pass runs after the walk finishes).  The
   caller threads the flag through explicitly for that reason; see
   [warn_predicate_decls]. `cap verified` promises "if it compiles, it is
   proved" — a contract that provably enforces nothing is exactly the shape
   that promise exists to rule out, so under `cap verified` this is an error,
   matching [check_call]/[check_post]'s own escalation. *)
let warn_iface_method_refinement (errctx : Err.ctx) ~(strict : bool) (m : A.method_decl) : unit =
  let msg =
    Printf.sprintf
      "the interface signature of `%s` carries a refinement, which enforces \
       nothing: an interface method signature is never read by the refinement \
       checker, so no call site is obliged by this predicate and no body may \
       assume it. Write the refinement on the corresponding `impl` method's own \
       signature instead — a refinement on its return type is always checked, \
       and one on a parameter is enforced when the method name is unambiguous \
       (exactly one `impl` defines it and no top-level `fn` shares the name)."
      m.A.md_name.A.txt
  in
  if strict then Err.error ~code:Err.Code.refinement_ignored errctx ~span:m.A.md_name.A.span msg
  else Err.warning ~code:Err.Code.refinement_ignored errctx ~span:m.A.md_name.A.span msg

(* ── `sig` signature refinement warning ────────────────────────────────────
   A refinement in a `sig` module signature (`A.sig_def`'s [sig_fns]) is inert
   for the same structural reason the interface one is: nothing in this pass
   reads [sig_fns].  [visit_decl] has no `DSig` arm that descends, and the
   signature is an ASCRIPTION — it constrains what a module exports, not what
   any particular function body does, so there is no `fn_def` for the predicate
   to attach to and no call site that consults it.

   The remedy is the module's own `fn` definition, where a parameter refinement
   obliges callers and a return refinement is discharged against the body.

   Emits unconditionally: the caller has already established
   [ty_has_refinement]. *)
let warn_sig_fn_refinement (errctx : Err.ctx) (sig_name : A.name) (fn_name : A.name) : unit =
  Err.warning ~code:Err.Code.refinement_ignored errctx ~span:fn_name.A.span
    (Printf.sprintf
       "the `sig %s` signature of `%s` carries a refinement, which enforces \
        nothing: a `sig` signature is never read by the refinement checker, so \
        no call site is obliged by this predicate and no body may assume it. \
        Write the refinement on the module's own `fn` definition instead, where \
        a parameter refinement obliges callers and a return refinement is \
        checked against the body."
       sig_name.A.txt fn_name.A.txt)

(* ── `extern` signature refinement warning ─────────────────────────────────
   A refinement on an `extern` function's parameter or return type is inert,
   and here the reason is not merely that the pass does not walk it — it is
   that it CANNOT be honoured.  The callee is foreign C, so:
     · a RETURN refinement is an unverifiable claim: there is no March body to
       discharge it against, and assuming it would be UNSOUND rather than
       merely missing;
     · a PARAMETER refinement has a March-side call site that could in
       principle be obliged, but the extern declaration is not a `fn_def` and
       registers no contract, so today it obliges nothing.
   The remedy is a March wrapper: put the parameter refinement on the wrapper,
   where callers are obliged, and CHECK the foreign result at runtime rather
   than asserting it in a type.

   Emits unconditionally: the caller has already established
   [ty_has_refinement]. *)
let warn_extern_fn_refinement (errctx : Err.ctx) (ef : A.extern_fn) : unit =
  Err.warning ~code:Err.Code.refinement_ignored errctx ~span:ef.A.ef_name.A.span
    (Printf.sprintf
       "the `extern` signature of `%s` carries a refinement, which enforces \
        nothing: the callee is not March code, so the refinement checker \
        obliges no caller with it and can discharge no claim about the value it \
        returns. Wrap the extern in a March `fn` and write the parameter \
        refinement there, where call sites are obliged; a foreign RESULT cannot \
        be verified at all and must be checked at runtime rather than asserted \
        in its type."
       ef.A.ef_name.A.txt)

let rec warn_predicate_expr_tys (errctx : Err.ctx) (e : A.expr) : unit =
  let ge = warn_predicate_expr_tys errctx in
  match e with
  | A.ELit _ | A.EVar _ | A.EHole _ | A.EResultRef _ -> ()
  | A.EApp (f, args, _) -> ge f; List.iter ge args
  | A.ECon (_, es, _) | A.EAtom (_, es, _) | A.ETuple (es, _) -> List.iter ge es
  | A.ELam (ps, body, _) ->
    List.iter (fun (p : A.param) -> Option.iter (warn_predicate_ty errctx) p.A.param_ty) ps;
    ge body
  | A.EBlock (es, _) -> List.iter ge es
  | A.ELet (b, _) ->
    Option.iter (warn_predicate_ty errctx) b.A.bind_ty;
    ge b.A.bind_expr
  | A.EMatch (e, brs, _) ->
    ge e;
    List.iter
      (fun (br : A.branch) ->
        Option.iter ge br.A.branch_guard;
        ge br.A.branch_body)
      brs
  | A.ERecord (fs, _) -> List.iter (fun (_, e) -> ge e) fs
  | A.ERecordUpdate (e, fs, _) -> ge e; List.iter (fun (_, e) -> ge e) fs
  | A.EField (e, _, _) -> ge e
  | A.EIf (c, t, e, _) -> ge c; ge t; ge e
  | A.ERestrict (es, b, _) -> List.iter ge es; ge b
  | A.EMock (es, h, b, _) -> List.iter ge (es @ [ h ]); ge b
  | A.ECond (arms, _) -> List.iter (fun (c, b) -> ge c; ge b) arms
  | A.EPipe (a, b, _) -> ge a; ge b
  | A.EAnnot (e, t, _) -> ge e; warn_predicate_ty errctx t
  | A.ESend (a, b, _) -> ge a; ge b
  | A.ESpawn (e, _) -> ge e
  | A.EDbg (eo, _) -> Option.iter ge eo
  | A.ELetFn (_, ps, ret_ty, body, _) ->
    List.iter (fun (p : A.param) -> Option.iter (warn_predicate_ty errctx) p.A.param_ty) ps;
    Option.iter (warn_predicate_ty errctx) ret_ty;
    ge body
  | A.ELetQ (_, e1, e2, _) | A.ELetStar (_, e1, e2, _) -> ge e1; ge e2
  | A.EAssert (e, _) -> ge e
  | A.EProof (pr, _) -> List.iter ge (A.proof_children pr)
  | A.ESigil (_, e, _) -> ge e
  | A.ERefineMsg (e, _, _) -> ge e

(* Exhaustive over [A.decl], for the same reason the obligation walks are: the
   `| _ -> ()` this replaced meant the "not a measure or known predicate"
   warning never fired for a refinement written on an `impl` or `interface`
   method — precisely where the widened checks now CONSUME such predicates, so
   an unrecognized one there was both unchecked and unmentioned. *)
(* Whether [decls] itself declares `cap verified` — the same test
   [visit_decls] applies, extracted so [warn_predicate_decls] (which runs
   AFTER [visit_decls] has already restored [strict_verified], see that
   function's [Fun.protect]) can recompute the same fact independently rather
   than reading a ref that no longer holds it. *)
let decls_declare_verified (decls : A.decl list) : bool =
  List.exists (function A.DOpts (opts, _) -> List.mem "verified" opts | _ -> false) decls

(* [strict]: whether the ENCLOSING decl list (module or `describe` block) is
   under `cap verified`.  Mirrors [strict_verified]'s own scoping rule from
   [visit_decls]: a nested `mod` does not inherit its parent's `cap verified`
   and recomputes from its own decls (below); a `describe` block is not a
   module and inherits the flag unchanged, matching [visit_decl]'s own
   [visit_group] treatment of `DDescribe`. *)
let rec warn_predicate_decls ?(path = "") ?(in_scope : scope_fn list = []) (errctx : Err.ctx)
    ~(strict : bool) (decls : A.decl list) : unit =
  let in_scope =
    List.filter_map
      (function
        | A.DFn (fd, _) ->
          let n = fd.A.fn_name.A.txt in
          Some { sf_name = n; sf_qualified = (if path = "" then n else path ^ "." ^ n); sf_span = fd.A.fn_name.A.span }
        | _ -> None)
      decls
    @ in_scope
  in
  let set_fns =
    List.filter_map
      (function
        | A.DFn (fd, _) ->
          (match Option.map strip_refine_ty fd.A.fn_ret_ty with
           | Some (A.TyCon ({ A.txt = "Set"; _ }, [ t ])) -> Some (fd.A.fn_name.A.txt, t)
           | _ -> None)
        | _ -> None)
      decls
  in
  let warn_fn (fd : A.fn_def) =
    check_set_element_types errctx ~set_fns fd;
    (* Abstract refinements, design §1.  Runs here for the same reason the
       vocabulary warning does: [registered_measures] is populated, so a user
       `@[measure]` is not mistaken for a predicate variable. *)
    Refine_abstract.check ~entry_shaped:(fun ~name_of c s -> entry_shaped ~name_of c s) errctx
      ~is_known:known_predicate_fn fd;
    let abstract_refs = Refine_abstract.names ~is_known:known_predicate_fn fd in
    if not (is_lemma fd && (Lemma_reduce.requested fd || Lemma_symbolic.requested fd)) then
      Option.iter (warn_predicate_ty ~abstract_refs ~in_scope errctx) fd.A.fn_ret_ty;
    List.iter
      (fun (c : A.fn_clause) ->
        List.iter
          (function
            | A.FPNamed p | A.FPDefault (p, _) ->
              Option.iter (warn_predicate_ty ~abstract_refs ~in_scope errctx) p.A.param_ty
            | A.FPPat _ -> ())
          c.A.fc_params;
        warn_predicate_expr_tys errctx c.A.fc_body)
      fd.A.fn_clauses
  in
  let expr = warn_predicate_expr_tys errctx in
  List.iter
    (function
      | A.DFn (fd, _) -> warn_fn fd
      | A.DMod (name, _, ds, _) ->
        let path = if path = "" then name.A.txt else path ^ "." ^ name.A.txt in
        warn_predicate_decls ~path ~in_scope errctx ~strict:(decls_declare_verified ds) ds
      | A.DDescribe (_, ds, _) -> warn_predicate_decls ~path ~in_scope errctx ~strict ds
      | A.DImpl (idf, _) -> List.iter (fun (_, fd) -> warn_fn fd) idf.A.impl_methods
      | A.DInterface (idf, _) ->
        List.iter
          (fun (m : A.method_decl) ->
            (* Either the signature carries a refinement — in which case the
               whole thing is inert and [warn_iface_method_refinement] says so —
               or it does not, in which case [warn_predicate_ty] has nothing to
               find.  Running BOTH would append "annotate the function
               `@[measure]`" to a signature where no annotation can help:
               following that advice leaves the contract enforcing nothing just
               the same, and a misleading remedy costs more here than a missing
               one.  The vocabulary warning still fires once the predicate is
               moved to the `impl` method, which is where it can act. *)
            if ty_has_refinement m.A.md_ty then warn_iface_method_refinement errctx ~strict m
            else warn_predicate_ty errctx m.A.md_ty;
            (* A DEFAULT body is real code; it is walked as such and is not
               part of the signature this warning is about. *)
            Option.iter expr m.A.md_default)
          idf.A.iface_methods
      | A.DLet (_, b, _) ->
        Option.iter (warn_predicate_ty errctx) b.A.bind_ty;
        expr b.A.bind_expr
      | A.DActor (_, _, ad, _) ->
        expr ad.A.actor_init;
        List.iter (fun (h : A.actor_handler) -> expr h.A.ah_body) (A.actor_body_handlers ad);
        Option.iter expr ad.A.actor_invariant
      | A.DApp (app, _) ->
        expr app.A.app_body;
        Option.iter expr app.A.app_on_start;
        Option.iter expr app.A.app_on_stop
      | A.DTest (t, _) -> expr t.A.test_body
      | A.DSetup (e, _) | A.DSetupAll (e, _) -> expr e
      (* `DSig` and `DExtern` used to sit in the "not walked" list below under
         the label "inert: no type annotation or expression that can carry a
         refinement predicate".  That label was FALSE for both and was
         demonstrated so by probe: `sig Store do fn put : Int -> {Int | _ > 0}
         end` exited 0 with no diagnostic at all.  Both are now walked, on the
         same footing as `DInterface` — same shape, same reason, and the same
         either/or between the inert-signature warning and the vocabulary one
         (running both would append "annotate the function `@[measure]`" to a
         position where no annotation can help). *)
      | A.DSig (sig_name, sd, _) ->
        List.iter
          (fun ((fn_name : A.name), (t : A.ty)) ->
            if ty_has_refinement t then warn_sig_fn_refinement errctx sig_name fn_name
            else warn_predicate_ty errctx t)
          sd.A.sig_fns
      | A.DExtern (ed, _) ->
        List.iter
          (fun (ef : A.extern_fn) ->
            let tys = ef.A.ef_ret_ty :: List.map snd ef.A.ef_params in
            if List.exists ty_has_refinement tys then warn_extern_fn_refinement errctx ef
            else List.iter (warn_predicate_ty errctx) tys)
          ed.A.ext_fns
      (* ── Not walked.  Named so a new decl form breaks the build. ──
         Genuinely inert: none of these carries a type annotation or expression
         that can hold a refinement predicate.  Do not re-derive that claim by
         eyeballing the list — it was load-bearing and wrong for `DSig`/`DExtern`
         until they were moved out of it above.  Probe a candidate before adding
         it here. ── *)
      | A.DType _ | A.DAlwaysLinearType _  (* refinements in a type DEFINITION
                                              are checked where they are used *)
      | A.DProtocol _ | A.DTransitions _
      | A.DNeeds _ | A.DProofCap _ | A.DOpts _
      | A.DDeriving _ | A.DSatisfy _       (* desugared into DImpl before this *)
      | A.DUse _ | A.DAlias _ -> ())
    decls

(* =================================================================
   §21 The declaration walk
   ================================================================= *)

(* The scalar demand entry point at a top-level function's RETURN TAIL
   ([Refine_post.tail_demand]; design 2026-10-18 element-flow follow-ups,
   phase 2, and the fold-accumulator design's §3.1).  The post engine checks a
   tail against the clause's parameters alone, so the env here is built from
   those: [sc] is the post engine's own, the callback and container envs come
   from the parameter list, and every parameter name is a local for name
   resolution.  [`Na] (the tail's skip unchanged) when the tail mentions a
   name bound on the way down to it ([bound]: an inner `let`, a `match`
   binder, a local `fn`): read through the parameter env, that name would
   mean the parameter or a global, not the binding the tail sees (phase 0's
   z2 rule). *)
let tail_demand_impl ~root (ctx : rctx) defs : Refine_post.tail_demand =
 fun ~path ~bound ~params ~sc d e ->
  match e with
  | A.EApp (A.EVar _, _, sp) when not (List.exists (fun n -> expr_mentions [ n ] e) bound) ->
    let names = List.concat_map fnparam_binders params in
    let ctx = local_shadow ~spans:(List.concat_map fnparam_spans params) ctx names in
    let re = List.fold_left recenv_add_fnparam [] params in
    let cb = List.fold_left cb_add_fnparam [] params in
    let ce = cont_of_fnparams params in
    let cx = cx_of ~root (Err.create ()) defs ctx path [] sc re cb ce in
    scalar_demand ~root defs ctx cb ce cx ~span:sp e d
  | _ -> `Na

let () = Refine_post.tail_demand_of := tail_demand_impl

(* Would [fd]'s return verify, with every OTHER contract of [defs] lent to
   it?  The inference oracle's TRUE test (demand chains, 2026-10-24): the
   same check [gate_unverified_posts] makes, under a lookup in which the
   function's own key ([qualified]) has no return, so its tail calls to
   itself never see the hypothesis.  [defs] must already be gated (only
   proved or assumed returns), as the oracle's [prepare] leaves it. *)
let post_holds_lent ~root errctx ~(defs : (string, fn_sig option) Hashtbl.t) ~(qualified : string)
    (fd : A.fn_def) : bool =
  let d = Hashtbl.copy defs in
  (match Hashtbl.find_opt d qualified with
   | Some (Some sg) -> Hashtbl.replace d qualified (Some { sg with ret = None })
   | _ -> ());
  let modpath =
    match String.rindex_opt qualified '.' with Some i -> String.sub qualified 0 i | None -> ""
  in
  let ctx = { rctx0 with modpath } in
  with_tail_demand (tail_demand_impl ~root ctx d) (fun () ->
      with_post_lookup (postcond_of ctx d) (fun () -> check_fn_post_verdict ~root errctx ~emit:false fd))

(* [assume_params:false] walks the body with the parameter refinements erased,
   so none of them can discharge anything.  Used for an `impl` method whose
   contract [collect_all_defs] could not adopt unambiguously: with no caller
   obliged to establish the predicate, assuming it inside the body would be
   assume-without-check.  The POSTcondition check still sees the original
   [fd] — a return refinement is verified, not assumed, and verifying it
   against the declared parameters is exactly right. *)
(* The predicate text a trusted element-return entry is recorded under: its
   slot facts and relations, joined (a literal `true` slot says nothing). *)
let entry_pred_str (e : entry) : string =
  let rec go (e : entry) = List.concat_map slot e.slots @ List.map (fun (r : rel) -> pred_str r.rel_pred) e.rels
  and slot = function
    | None | Some (Refined (_, A.ELit (A.LitBool true, _), _)) -> []
    | Some (Refined (_, p, _)) -> [ pred_str p ]
    | Some (Container inner) -> go inner
  in
  match go e with [] -> "<element refinement>" | ps -> String.concat " && " ps

(* An `@[assume]` function's element return (multi-arg design §7.2): its
   entries, read under [fd]'s own abstract refinements (the caller sets
   [current_abstracts]).  [None]: not assumed, or no element return. *)
let assumed_elem_return (fd : A.fn_def) : ret_elems option =
  if is_assumed fd then ret_elems_of_ty fd.A.fn_ret_ty else None

let visit_fn ~root errctx defs ?(assume_params = true) (ctx : rctx) (fd : A.fn_def) : unit =
  let is_trusted = List.mem "trusted" fd.A.fn_attrs in
  (* `@[trusted]` outside `cap verified` changes no behaviour at all — [note]
     only consults [trusted_fn] inside the [strict_verified] escalation
     branch.  An attribute that silently does nothing is exactly the failure
     mode this subsystem keeps producing, so say so. *)
  if is_trusted && not !strict_verified then
    Err.warning ~code:Err.Code.attribute_no_effect errctx ~span:fd.A.fn_name.A.span
      (Printf.sprintf
         "`@[trusted]` on `%s` has no effect here: this function is not inside \
          a `cap verified` module, so there is no escalation for it to \
          suppress. Add `cap verified` to this module, or remove the attribute."
         fd.A.fn_name.A.txt);
  (* Scoped to exactly this function, mirroring [strict_verified]'s own
     save/restore around a decl list — a nested `fn` (there is no such thing
     in March, but a fresh call into [visit_fn] for a sibling clearly must not
     inherit this) never sees a stale `true` left behind by a caller. *)
  (* `@[assume]` on a function with no refined return assumes nothing — say
     so, exactly as the `@[trusted]` no-effect case above does. *)
  if is_assumed fd && assumed_return fd = None
     && (let saved = !current_abstracts in
         current_abstracts := Refine_abstract.names ~is_known:known_predicate_fn fd;
         Fun.protect ~finally:(fun () -> current_abstracts := saved)
           (fun () -> assumed_elem_return fd = None)) then
    Err.warning ~code:Err.Code.attribute_no_effect errctx ~span:fd.A.fn_name.A.span
      (Printf.sprintf
         "`@[assume]` on `%s` has no effect: it declares no refined return \
          type, so there is no postcondition to assume."
         fd.A.fn_name.A.txt);
  let saved_proof_depth = !proof_depth in
  proof_depth := 0;
  let saved_trusted = !trusted_fn in
  let saved_enclosing = !enclosing_fn in
  let saved_abstracts = !current_abstracts in
  let saved_fn_sorts = !fn_sorts in
  fn_sorts := Fn_value.passes_fn fd;
  trusted_fn := is_trusted;
  enclosing_fn := Some fd;
  (* `p` is uninterpreted for exactly this walk (design 2026-09-20 §2a). *)
  current_abstracts := Refine_abstract.names ~is_known:known_predicate_fn fd;
  (* Constant-function folding is suspended for any name this function
     binds locally — see [const_shadowed].  Saved and restored like the two
     cells above rather than reset, for the same reason. *)
  let saved_shadowed = Hashtbl.copy const_shadowed in
  Hashtbl.reset const_shadowed;
  List.iter (fun n -> Hashtbl.replace const_shadowed n ()) (fn_binders fd);
  (match !enclosing_fn_probe with
   | Some probe -> probe fd
   | None -> ());
  Fun.protect
    ~finally:(fun () ->
      Hashtbl.reset const_shadowed;
      Hashtbl.iter (fun n () -> Hashtbl.replace const_shadowed n ()) saved_shadowed;
      proof_depth := saved_proof_depth;
      fn_sorts := saved_fn_sorts;
      trusted_fn := saved_trusted;
      enclosing_fn := saved_enclosing;
      current_abstracts := saved_abstracts)
    (fun () ->
    (* Annotated-accumulator facts are read only by the walk that proved
       them ([Refine_resolve.annotated_acc_facts]). *)
    Hashtbl.reset annotated_acc_facts;
    (* [ih_prepare]'s calls-only walk needs a lemma's call obligations, not
       its theorem. *)
    let lemma = is_lemma fd && Hashtbl.mem lemma_valid fd.A.fn_name.A.span && not !calls_only_walk in
    (* A stdlib lemma the manifest admitted: its theorem is recorded trusted
       and its body is not walked again. *)
    let manifest_lemma = lemma && Hashtbl.mem lemma_manifest_ok fd.A.fn_name.A.span in
    if manifest_lemma then
      Obligation.record
        { Obligation.span = fd.A.fn_name.A.span; callee = fd.A.fn_name.A.txt
        ; predicate = (match Refine_post.assumed_return fd with Some p -> pred_str p | None -> "?")
        ; verdict = Obligation.Trusted; kind = Obligation.Postcondition; inst = None };
    let symbolic = Lemma_symbolic.requested fd in
    let compute = lemma && not manifest_lemma && (symbolic || Lemma_reduce.requested fd) in
    (if compute then
       match Refine_post.assumed_return fd with
       | None -> assert false
       | Some p ->
         let span = fd.A.fn_name.A.span and callee = fd.A.fn_name.A.txt in
         let verdict = match (if symbolic then Lemma_symbolic.prove else Lemma_reduce.prove) fd p with
           | Ok () -> Obligation.Proved
           | Error why ->
             Err.error ~code:Err.Code.lemma_unproved errctx ~span
               (Printf.sprintf "cannot prove lemma `%s` by %s: %s" callee (if symbolic then "symbolic evaluation" else "reduction") why);
             Obligation.Skipped Obligation.Solver_undecided
         in
         Obligation.record { span; callee; predicate = pred_str p; verdict;
                             kind = Obligation.Postcondition; inst = None });
    let lemma = lemma && not manifest_lemma && not compute in
    let post_walk = !post_walk_span = Some fd.A.fn_name.A.span in
    if not !calls_only_walk && not post_walk && List.mem "local_delivery" fd.A.fn_attrs then begin
      let name = fd.A.fn_name.A.txt in
      let span = fd.A.fn_name.A.span in
      let result =
        match List.filter (String.equal "local_delivery") fd.A.fn_attrs,
              List.assoc_opt "local_delivery" fd.A.fn_attr_args with
        | [_], Some [expected] -> Refine_actor_delivery.check fd expected
        | _ -> Error (Refine_actor_effect.Unsupported (span, "specify one expected observation"))
      in
      let verdict = match result with
        | Ok () -> Obligation.Proved
        | Error (Unsupported (sp, why) | Mismatch (sp, why)) ->
          if !strict_verified then
            Err.error ~code:Err.Code.refinement_unverified errctx ~span:sp
              (Printf.sprintf "cannot verify local_delivery on `%s`: %s" name why);
          Obligation.Skipped (Obligation.Actor_effect_unproved why)
      in
      Obligation.record { span; callee = name ^ ".delivery"; predicate = Refine_actor_delivery.obligation_predicate;
                          verdict; kind = Obligation.Postcondition; inst = None }
    end;
    if (not !calls_only_walk) && (not (is_lemma fd)) && not post_walk then begin
      let saved_prefix = !Refine_post.lemma_prefix in
      Refine_post.lemma_prefix := ctx.modpath;
      Fun.protect ~finally:(fun () -> Refine_post.lemma_prefix := saved_prefix) @@ fun () ->
      with_tail_demand (tail_demand_impl ~root ctx defs) (fun () ->
          with_post_lookup (postcond_of ctx defs) (fun () -> check_fn_post ~root errctx fd))
    end;
    let saved_lemma_walk = !lemma_walk and saved_lemma_body = !lemma_body in
    lemma_body := is_lemma fd && Hashtbl.mem lemma_valid fd.A.fn_name.A.span;
    lemma_walk :=
      (if post_walk then
         match Refine_post.unit_forall_post fd, Refine_post.return_refine_ext fd, fd.A.fn_ret_ty, fd.A.fn_clauses with
         | Some p, _, _, [ c ] ->
           let base = sig_of_fn fd in
           let sg, args = goal_sig ~base base.param_names p in
           Some { lw_name = fd.A.fn_name.A.txt; lw_sig = sg; lw_args = args; lw_tails = lemma_tails Return_fact c.A.fc_body;
                  lw_verdicts = []; lw_goal = Return_fact }
         | None, Some (binder, p, m), Some (A.TyRefine (base_ty, _, _)), [ c ]
           when (match m with None -> true | Some s -> is_tuple_adt s)
                || Refine_post.parameter_tag_post_walk fd binder p m ->
           let base = sig_of_fn fd in
           let sg, args = goal_sig ~base base.param_names p in
           let sort = if scalar_sort_of_marker m <> None then m else None in
           let rp = { (List.hd sg.refined) with Refine_encode.binder; sort } in
           let sg = { sg with refined = [ rp ]; param_tys = Some base_ty :: List.tl sg.param_tys;
                              param_scalar = scalar_sort_or_int sort :: List.tl sg.param_scalar } in
           Some { lw_name = fd.A.fn_name.A.txt; lw_sig = sg; lw_args = args; lw_tails = lemma_tails Return_value c.A.fc_body;
                  lw_verdicts = []; lw_goal = Return_value }
         | _ -> None
       else if not lemma then None
       else
         match Refine_post.assumed_return fd, fd.A.fn_clauses with
         | Some p, [ c ] ->
           let base = sig_of_fn fd in
           let sg, args = goal_sig ~base base.param_names p in
           Some { lw_name = fd.A.fn_name.A.txt; lw_sig = sg; lw_args = args; lw_tails = lemma_tails Theorem c.A.fc_body;
                  lw_verdicts = []; lw_goal = Theorem }
         | _ -> None);
    Fun.protect ~finally:(fun () -> lemma_walk := saved_lemma_walk; lemma_body := saved_lemma_body) @@ fun () ->
    let walked =
      if manifest_lemma then { fd with A.fn_clauses = [] }
      else if assume_params then fd
      else strip_param_refinements fd
    in
    last_elem_return_proved := ret_elems_of_ty fd.A.fn_ret_ty <> None;
    (* An ASSUMED element return (§7.2): one `trusted` postcondition per
       entry at the definition, and no tail is walked for it. *)
    let assumed_er = assumed_elem_return fd in
    (match assumed_er with
     | Some er ->
       List.iter
         (fun e ->
           Obligation.record
             { Obligation.span = fd.A.fn_name.A.span; callee = fd.A.fn_name.A.txt
             ; predicate = entry_pred_str e; verdict = Obligation.Trusted
             ; kind = Obligation.Postcondition; inst = None })
         (ret_entries er)
     | None -> ());
    List.iter
      (fun (c : A.fn_clause) ->
        let sc = List.fold_left scope_add_fnparam [] c.A.fc_params in
        let re = List.fold_left recenv_add_fnparam [] c.A.fc_params in
        let cb = List.fold_left cb_add_fnparam [] c.A.fc_params in
        let ce = cont_of_fnparams c.A.fc_params in
        (* A container-typed RETURN (`: List({Int | p})`) is an element
           obligation on every tail.  [visit] checks each tail when it
           reaches it, with the facts in scope there ([ret_elem_demand]); a
           tail it never reaches is checked below under the path [tails]
           computes and the parameter-only env, the pre-2026-09-18 rule. *)
        let label = Printf.sprintf "return of %s" fd.A.fn_name.A.txt in
        let demand =
          match ret_elems_of_ty fd.A.fn_ret_ty with
          | Some _ when assumed_er <> None || !calls_only_walk -> None
          | Some er ->
            let base = match c.A.fc_guard with Some g -> [ (g, false) ] | None -> [] in
            let ts =
              elem_return_tails errctx ~label ~fname:fd.A.fn_name.A.txt ~span:c.A.fc_span
                ~verdict:last_elem_return_proved
                ~pnames:(List.concat_map fnparam_binders c.A.fc_params)
                base c.A.fc_body er
            in
            Some (er, ts, ref (List.map (fun (_, t, _) -> t) ts))
          | None -> None
        in
        let outer_ctx = ctx in
        (* The structural induction hypothesis for this clause (see
           [elem_ret_hyp]): only while gating, or once proved. *)
        let fn_key = if ctx.modpath = "" then fd.A.fn_name.A.txt else ctx.modpath ^ "." ^ fd.A.fn_name.A.txt in
        let hyp =
          match demand with
          | Some (er, _, _) when !gating_elem_returns || Hashtbl.mem elem_ret_proved fn_key ->
            let rebound =
              ambiguous_names (List.concat_map fnparam_binders c.A.fc_params) c.A.fc_body
            in
            let sets =
              List.map
                (function
                  | A.FPNamed p | A.FPDefault (p, _) ->
                    let set =
                      structural_subvars
                        ~params:(List.concat_map fnparam_binders c.A.fc_params)
                        p.A.param_name.A.txt c.A.fc_body
                    in
                    List.iter (Hashtbl.remove set) rebound;
                    set
                  | A.FPPat _ -> Hashtbl.create 1)
                c.A.fc_params
            in
            (* Each abstract refinement's definer parameter, with the
               [cbenv] entry this clause starts with ([hyp_applies]).  A
               definer the env does not hold (no callback signature)
               leaves no way to tell it apart from a rebinding: no
               hypothesis at all. *)
            let definers =
              List.map
                (fun p ->
                  match Refine_abstract.definer_index ~is_known:known_predicate_fn fd p with
                  | Some i ->
                    (match List.nth_opt c.A.fc_params i with
                     | Some (A.FPNamed prm | A.FPDefault (prm, _)) ->
                       let n = prm.A.param_name.A.txt in
                       Option.map (fun sg -> (i, n, sg)) (List.assoc_opt n cb)
                     | _ -> None)
                  | None -> None)
                !current_abstracts
            in
            (* Closed, or (phase 4, §2.3) relational over the function's own
               formals, read at each self-call's actuals ([lend_entry]).  A
               definition whose clauses spell their parameters differently
               gets no relational hypothesis ([uniform_formals]). *)
            let formals = uniform_formals fd in
            let usable e =
              entry_is_closed e
              || match formals with Some formals -> entry_movable ~formals e | None -> false
            in
            if List.for_all usable (ret_entries er) && List.for_all Option.is_some definers then
              Some
                ( (fd.A.fn_name.A.txt, fd.A.fn_name.A.span), sets, er, List.filter_map Fun.id definers
                , Option.value ~default:[] formals )
            else None
          | _ -> None
        in
        (* A PARAMETER named like a module-level function shadows it for callee
           resolution inside this body too — see [local_shadow]. *)
        let ctx =
          local_shadow ~spans:(List.concat_map fnparam_spans c.A.fc_params) ctx
            (List.concat_map fnparam_binders c.A.fc_params)
        in
        let path = match c.A.fc_guard with Some g -> [ (g, false) ] | None -> [] in
        (* A record-typed parameter's refined fields are facts here: every
           construction of that record was obliged to establish them. *)
        let path = path @ fnparams_field_facts ~span:c.A.fc_span c.A.fc_params in
        let path = path @ fnparams_call_facts c.A.fc_params in
        let saved_demand = !ret_elem_demand and saved_hyp = !elem_ret_hyp in
        ret_elem_demand :=
          (match demand with
           | Some (er, _, remaining) -> Some (label, er, c.A.fc_span, remaining, last_elem_return_proved)
           | None -> None);
        elem_ret_hyp := hyp;
        Fun.protect
          ~finally:(fun () ->
            ret_elem_demand := saved_demand;
            elem_ret_hyp := saved_hyp)
          (fun () -> visit ~root errctx defs ctx path [] sc re cb ce c.A.fc_body);
        let saved_hyp = !elem_ret_hyp in
        elem_ret_hyp := hyp;
        Fun.protect ~finally:(fun () -> elem_ret_hyp := saved_hyp) @@ fun () ->
        (match demand with
         | Some (er, ts, remaining) ->
           check_leftover_tails ~root errctx defs outer_ctx [] sc re cb ce ~label
             ~fname:fd.A.fn_name.A.txt ~span:c.A.fc_span ~verdict:last_elem_return_proved er ts
             remaining
         | None -> ()))
      walked.A.fn_clauses;
    match !lemma_walk with
    | Some lw when lw.lw_goal <> Theorem ->
      post_walk_ok := lw.lw_tails = [] && lw.lw_verdicts <> []
                      && List.for_all (( = ) Obligation.Proved) lw.lw_verdicts;
      Refine_post.post_walk_verdicts :=
        List.rev lw.lw_verdicts
        @ List.map (fun _ -> Obligation.Skipped Obligation.Solver_undecided) lw.lw_tails
    | Some lw ->
      let n = List.length lw.lw_verdicts + List.length lw.lw_tails in
      let k = List.length (List.filter (( = ) Obligation.Proved) lw.lw_verdicts) in
      if k < n || n = 0 then begin
        let msg =
          Printf.sprintf
            "the lemma `%s` is not proved: its theorem `%s` was shown on %d of the %d paths through \
             its body, so calls to it give no facts"
            lw.lw_name
            (match Refine_post.assumed_return fd with Some p -> pred_str p | None -> "?")
            k n
          ^ (match Refine_post.assumed_return fd with Some p -> March_ast.Bounded_pred.witness_hint p | None -> "")
        in
        match Hashtbl.find_opt Refine_call.lemma_refuted (fd.A.fn_name.A.span, lw.lw_name) with
        | Some (_, at) ->
          (* The solver's model, run in the interpreter, makes the theorem
             false: a definite failure, not an unproved one. *)
          Err.error ~code:Err.Code.refinement_violated errctx ~span:fd.A.fn_name.A.span
            (Printf.sprintf "the lemma `%s` is false: its theorem `%s` does not hold at %s" lw.lw_name
               (match Refine_post.assumed_return fd with Some p -> pred_str p | None -> "?")
               at)
        | None ->
        if !strict_verified then Err.error ~code:Err.Code.lemma_unproved errctx ~span:fd.A.fn_name.A.span msg
        else Err.warning ~code:Err.Code.lemma_unproved errctx ~span:fd.A.fn_name.A.span msg
      end
    | None -> ())

(* The gate's verdict for a lemma ([Refine_post.lemma_verdict]): a silent walk
   of its body, as [term_scratch_walk] runs one, proved iff every tail is. *)
let rec lemma_scratch_verdict ~root defs (fd : A.fn_def) : bool =
  Hashtbl.mem lemma_manifest_ok fd.A.fn_name.A.span
  || Hashtbl.mem lemma_valid fd.A.fn_name.A.span
  && scratch_walk ~root defs fd (fun errs ->
         (* A refuted theorem draws `refinement_violated` instead of
            `lemma_unproved` (both at the lemma's name): not proved either.
            Looking for `lemma_unproved` alone admitted a refuted lemma, and
            its false theorem became a fact for every caller. *)
         not
           (List.exists
              (fun (d : Err.diagnostic) ->
                d.Err.code = Err.Code.lemma_unproved
                || (d.Err.code = Err.Code.refinement_violated && d.Err.span = fd.A.fn_name.A.span))
              (Err.sorted errs)))

(* [Refine_post.post_walk_verdict]: the same silent walk, checking [fd]'s
   result contract at every tail. Only for a module-level
   function: a block-local `fn` walked on its own would resolve its calls at
   module level, so a sibling local `uor` shadowing the module's `uor` would
   be read as the module's (its own check, [visit_local_fn], has the block's
   context; the walk does not). *)
and post_scratch_verdict ~root defs (fd : A.fn_def) : bool =
  Hashtbl.fold (fun _ (_, (f : A.fn_def)) acc -> acc || f.A.fn_name.A.span = fd.A.fn_name.A.span) fn_defs_tbl false
  &&
  let saved_span = !post_walk_span and saved_ok = !post_walk_ok in
  Fun.protect ~finally:(fun () -> post_walk_span := saved_span; post_walk_ok := saved_ok) @@ fun () ->
  post_walk_span := Some fd.A.fn_name.A.span;
  post_walk_ok := false;
  scratch_walk ~root defs fd (fun _ -> !post_walk_ok)

(* A walk of [fd] that leaves nothing behind (ledger, diagnostics, the
   walk's caches), answered by [result] over its diagnostics. *)
and scratch_walk ~root defs (fd : A.fn_def) (result_of : Err.ctx -> bool) : bool =
  with_proof_scratch @@ fun () ->
  let saved_acc = Hashtbl.copy annotated_acc_facts in
  let saved_ctr = !ret_ctr and saved_budget = !Witness.wall_budget in
  let saved_mal = !March_refine.Solver.malformed_count
  and saved_malm = !March_refine.Solver.malformed_messages in
  let saved_promoted = !promoted_sites and saved_locals = !local_elem_ret_proved in
  let saved_last = !last_elem_return_proved in
  let saved_verdicts = Hashtbl.copy term_verdicts in
  let result = ref false in
  Fun.protect
    ~finally:(fun () ->
      Hashtbl.reset annotated_acc_facts;
      Hashtbl.iter (Hashtbl.replace annotated_acc_facts) saved_acc;
      Hashtbl.reset term_verdicts;
      Hashtbl.iter (Hashtbl.replace term_verdicts) saved_verdicts;
      ret_ctr := saved_ctr;
      Witness.wall_budget := saved_budget;
      March_refine.Solver.malformed_count := saved_mal;
      March_refine.Solver.malformed_messages := saved_malm;
      promoted_sites := saved_promoted;
      local_elem_ret_proved := saved_locals;
      last_elem_return_proved := saved_last)
    (fun () ->
      Obligation.with_scratch (fun () ->
          let errs = Err.create () in
          let ctx = { rctx0 with modpath = !Refine_post.lemma_prefix } in
          with_fn_counters (fun () -> visit_fn ~root errs defs ctx fd);
          result := result_of errs));
  !result

(* The scope one decl list opens: its aliases and uses, its `cap verified`,
   and its once-per-list hint throttle ([unverified_hinted]).  [visit_decls]
   and [walk_final] share it. *)
let with_decl_scope (ctx : rctx) (decls : A.decl list) (f : rctx -> unit) : unit =
  (* Gather this scope's aliases/uses first so every function in the module sees
     them (matches lexical, module-wide visibility; inner modules inherit). *)
  let ctx =
    List.fold_left
      (fun ctx d ->
        match d with
        | A.DAlias (ad, _) -> { ctx with aliases = (ad.A.alias_name.A.txt, dotted ad.A.alias_path) :: ctx.aliases }
        | A.DUse (ud, _) ->
          (* [ctx.modpath] here is exactly the module that OWNS this `use` —
             [visit_decls]'s caller ([visit_decl]'s [A.DMod] arm) extends
             [modpath] BEFORE recursing into this fold, so tagging with the
             current [ctx.modpath] needs no extra plumbing.  See the [uses]
             field comment. *)
          { ctx with uses = (dotted ud.A.use_path, ud.A.use_sel, ctx.modpath) :: ctx.uses }
        | _ -> ctx)
      ctx decls
  in
  (* `cap verified` is scoped to the decl list that declares it — saved and
     restored here so a nested module neither inherits it nor leaks its own
     back out.  See [strict_verified] for why inheritance would be wrong. *)
  let saved_strict = !strict_verified in
  strict_verified := decls_declare_verified decls;
  (* Per-decl-list, for the same reason [strict_verified] is: a nested module is
     its own unit of advice, and one hint there should not silence the parent's
     (or vice versa). *)
  let saved_hinted = !unverified_hinted in
  unverified_hinted := false;
  Fun.protect
    ~finally:(fun () ->
      strict_verified := saved_strict;
      unverified_hinted := saved_hinted)
    (fun () -> f ctx)

let rec visit_decls ~root errctx defs (ctx : rctx) (decls : A.decl list) : unit =
  with_decl_scope ctx decls (fun ctx -> List.iter (visit_decl ~root errctx defs ctx) decls)

(* One declaration.  Every constructor of [A.decl] is named — there is NO
   wildcard, deliberately: for years this walk descended only into [DFn] and
   [DMod] and ended in `| _ -> ()`, so `cap no_panic` said nothing about a
   division inside an `impl` method, a top-level `let`, or an actor handler,
   and accepted programs that divided by zero at runtime.  With the match
   exhaustive, a 25th decl form is a COMPILE ERROR here rather than a silent
   hole — the same guarantee [stdlib_member_defs_ok] already gives. *)
and visit_decl ~root errctx defs (ctx : rctx) (d : A.decl) : unit =
  match d with
  | A.DMod _ | A.DDescribe _ -> visit_decl_scoped ~root errctx defs ctx d
  (* Every other decl is a unit of its own: see [with_fn_counters]. *)
  | _ ->
    if March_refine.Prof.on then
      (* By source file, for a split by stdlib / dependency / project. *)
      March_refine.Prof.span
        ("visit " ^ (match d with A.DFn (fd, _) -> fd.A.fn_name.A.span.A.file | _ -> "<other decls>"))
        (fun () -> with_fn_counters (fun () -> visit_decl_scoped ~root errctx defs ctx d))
    else with_fn_counters (fun () -> visit_decl_scoped ~root errctx defs ctx d)

and visit_decl_scoped ~root errctx defs (ctx : rctx) (d : A.decl) : unit =
  (* A bare expression that is not a function clause: no parameters, no guard,
     hence empty scope/recenv/cbenv and an empty path condition. *)
  let visit_expr e = visit ~root errctx defs ctx [] [] [] [] [] [] e in
  (* Decls that merely group other decls (`describe`) must NOT go through
     [visit_decls]: that would re-derive [strict_verified] from the inner list,
     which carries no `cap` directive of its own, and so would silently drop
     the enclosing module's capability.  A `describe` block is part of its
     module's scope, so it inherits. *)
  let visit_group ds = List.iter (visit_decl ~root errctx defs ctx) ds in
  match d with
  | A.DFn (fd, _) -> visit_fn ~root errctx defs ctx fd
  | A.DMod (name, _, ds, _) ->
    let modpath = if ctx.modpath = "" then name.A.txt else ctx.modpath ^ "." ^ name.A.txt in
    visit_decls ~root errctx defs { ctx with modpath } ds
  (* Each method body is an ordinary function body — but its parameter
     refinements may be assumed ONLY if callers are obliged to establish them,
     i.e. only if [collect_all_defs] adopted this method's contract under the
     name a caller would write.  When it could not (a `fn` owns the name, or
     two impls of the same interface define the method), the body is walked
     with the refinements stripped rather than silently trusted. *)
  | A.DImpl (idf, _) ->
    List.iter
      (fun ((mn : A.name), (fd : A.fn_def)) ->
        let assume_params = contract_is_enforced ctx defs mn.A.txt (sig_of_fn fd) in
        with_fn_counters (fun () -> visit_fn ~root errctx defs ~assume_params ctx fd))
      idf.A.impl_methods
  (* An interface's DEFAULT method body is real code; the signatures are not. *)
  | A.DInterface (idf, _) ->
    List.iter
      (fun (m : A.method_decl) -> Option.iter visit_expr m.A.md_default)
      idf.A.iface_methods
  | A.DLet (_, b, _) ->
    (* A top-level `let`'s own annotation must be CHECKED against its bound
       expression exactly as a block-level `let`'s is -- see
       [check_let_annotation] and its call site inside the [A.EBlock] case
       above.  There is no enclosing block to thread scope/path/lets/recenv
       through here, so all four start empty, matching [visit_expr]'s own
       convention just above; a top-level `let` also has no following
       sibling statements in THIS sense of "block", so there is nothing to
       admit the proved fact into afterward. *)
    ignore (check_let_annotation ~root errctx defs ctx [] [] [] [] b);
    visit_expr b.A.bind_expr
  | A.DActor (_, aname, ad, _) ->
    (* Actor state as an INDUCTIVE INVARIANT (plan phase 4).  The state's
       refined fields are (1) obliged at `init`, (2) obliged at every
       handler's result — an update `{ state with ... }` through [recenv]'s
       `state` entry, a fresh literal through its field set, checked at the
       handler's tails — and (3) assumed of the incoming `state` in every
       handler body.  (1)+(2) establish the invariant for every state value
       that can exist; (3) is the hypothesis they justify. *)
    let actor_facts = Hashtbl.create 8 in
    let ctx = { ctx with actor_facts = Some actor_facts } in
    let statement_claims e = Hashtbl.find_opt actor_facts (T.span_of_expr e) in
    let actor_sig = Hashtbl.find_opt !ctor_sigs.by_ctor aname.A.txt in
    let actor_sort = adt_sort_name aname.A.txt in
    let state_re = [ ("state", actor_sort) ] in
    let state_facts = facts_of_recenv_entry ~span:aname.A.span ("state", actor_sort) in
    (* [sc]: the handler's assumed parameter refinements; before 2026-11-04
       this ran with an empty scope, so `on Bump(n : {Int | _ > 0})` could not
       prove `{ count: state.count + n }` and the hint blamed nothing. *)
    let check_state_literal ?(sc = []) ~path (e : A.expr) =
      match actor_sig, e with
      | Some sg, A.ERecord (fields, sp) ->
        let cx = { root; errctx; postcond = postcond_of ctx defs; path; lets = []; sc; re = state_re; binds = ctx.binds; demand = None } in
        let fs = List.map (fun ((n : A.name), v) -> (n.A.txt, v)) fields in
        check_ctor_fields cx ~span:sp ~callee:aname.A.txt sg fs ~only:None;
        (* The ELEMENT slots of the state's fields too — but only when the
           literal's field set does not already name this actor through
           [by_fields]: then [visit]'s [ERecord] arm checks them, and a second
           check here would file every element obligation twice.  Without
           this, a state literal whose shape another record shares (`type
           Other = { xs : List(Int) }`) obliged no element at all. *)
        if Hashtbl.find_opt !ctor_sigs.by_fields (List.sort compare (List.map fst fs))
           <> Some aname.A.txt
        then
          check_field_elements ~root errctx defs ctx path [] [] state_re [] [] ~span:sp
            ~callee:aname.A.txt sg fs ~only:None
      | _ -> ()
    in
    check_state_literal ~path:[] ad.A.actor_init;
    (* `init(p : T, …)` parameters (D24) bind like handler parameters, but
       with their refinements STRIPPED: a `spawn(A, arg)` site is not an
       obliged position, so nothing has proved them.  The supervise block's
       child `init` arguments run in the same scope. *)
    let init_ps = List.map (fun p -> A.FPNamed p) ad.A.actor_init_params in
    let init_assumed =
      List.map (fun p -> A.FPNamed p) (strip_params_refinements ad.A.actor_init_params) in
    let init_sc = List.fold_left scope_add_fnparam [] init_assumed in
    let init_re = List.fold_left recenv_add_fnparam [] init_ps in
    let init_cb = List.fold_left cb_add_fnparam [] init_ps in
    let init_ctx =
      local_shadow ~spans:(List.concat_map fnparam_spans init_ps) ctx
        (List.concat_map fnparam_binders init_ps)
    in
    let init_cont = cont_of_fnparams init_ps in
    let visit_init e = visit ~root errctx defs init_ctx [] [] init_sc init_re init_cb init_cont e in
    visit_init ad.A.actor_init;
    Option.iter (fun (sc : A.supervise_config) ->
        List.iter (fun (sf : A.supervise_field) -> List.iter visit_init sf.A.sf_init_args)
          sc.A.sc_fields) ad.A.actor_supervise;
    List.iter
      (fun (h : A.actor_handler) ->
        (* Handler parameters bind exactly like named function parameters.
           Their REFINEMENTS are assumed only when the message's contract is
           enforced — every construction of `Msg(...)` in this program is
           obliged through [handler_sigs] — and walked stripped otherwise
           (a clashing name, see [Refine_scope.collect_handler_sigs]), the
           rule phase 0 set for every unobliged position.

           Stated trust boundary (plan decision (b)): a message that arrives
           from a REMOTE node was constructed by code this compiler did not
           check.  The assumption below is documented as that boundary in
           specs/lang/refinement-types.md rather than withheld. *)
        let ps = List.map (fun p -> A.FPNamed p) h.A.ah_params in
        (* A name another actor or a variant shares counts too: every
           construction of THIS actor's message is obliged, or recorded
           skipped `message-unresolved` ([handler_resolution]), and both
           backends drop another actor's or a variant's same-named value
           sent to this pid (compiled: unique message tags; interpreter:
           [Eval.handler_for_msg], since 2026-11-05). *)
        let enforced =
          Hashtbl.mem !handler_sigs h.A.ah_msg.A.txt
          || Hashtbl.mem !handler_sigs (Refine_scope.handler_key aname.A.txt h.A.ah_msg.A.txt) in
        let assumed = if enforced then h.A.ah_params else strip_params_refinements h.A.ah_params in
        let sc = List.fold_left scope_add_fnparam [] (List.map (fun p -> A.FPNamed p) assumed) in
        let re = List.fold_left recenv_add_fnparam state_re ps in
        let cb = List.fold_left cb_add_fnparam [] ps in
        let ctx =
          local_shadow ~spans:(List.concat_map fnparam_spans ps) ctx
            (List.concat_map fnparam_binders ps)
        in
        let path = state_facts @ fnparams_field_facts ~span:h.A.ah_msg.A.span ps in
        (* (2): a fresh state literal at a tail is a construction of THIS
           actor's state, whatever other record shares its field set. *)
        List.iter (fun (p, t) -> check_state_literal ~sc ~path:p t) (tails path h.A.ah_body);
        (* The parameters' ELEMENT refinements are assumed under the same
           rule as their scalar ones: only when the message is enforced.
           [strip_params_refinements] erases only an outermost refinement,
           so the element facts are withheld here instead. *)
        visit ~root errctx defs ctx path [] sc re cb (if enforced then cont_of_fnparams ps else [])
          h.A.ah_body)
      ad.A.actor_handlers;
    (* (4) The `@invariant` as an INDUCTIVE invariant (todo
       2026-11-06-invariant-unchecked-on-init-and-handlers; phase F of
       specs/2026-11-04-lemmas-hcr-actors-choreography-design.md).  Before
       this, the predicate was only read across a hot deploy, so
       `@invariant(count <= limit)` over `init { count: 50, limit: 10 }` built
       with no diagnostic.  Now `init` must establish it and every handler
       must re-establish it of the state it returns, assuming it of the
       incoming `state`: together, a theorem about every state a live actor
       can hold, which is what the deploy gate already takes it for.

       Each is stated as a function returning the state under
       `{v : <Actor> | inv(v)}` and checked by [check_fn_post_verdict], the
       return-contract checker (counterexamples, `cap verified` escalation,
       the ledger), worded as the invariant's ([with_post_subject]).  A
       handler's parameters carry their refinements exactly when the body
       walk above assumes them ([enforced]); `init`'s are stripped, as
       above.  The predicate's bare field names (and `state.f`) read the
       state, the spelling the schema and the deploy gate use.

       Scope (the inductive-invariants todo's boundary): a handler's sends
       and replies are other actors' business and not part of the claim; a
       restart re-runs `init`, which is checked; a hot migration installs a
       state the deploy gate checks against the new invariant. *)
    (match ad.A.actor_invariant with
     | Some inv when not !calls_only_walk ->
       let a = aname.A.txt in
       let nm sp s = { A.txt = s; A.span = sp } in
       let fields = List.map (fun (f : A.field) -> f.A.fld_name.A.txt) ad.A.actor_state in
       (* Each field read keeps the span it was written at: reflection looks
          a call argument's type up by span, so a synthesized span left
          `not_137(count)` an unreflectable predicate. *)
       let rec inv_of sp b (e : A.expr) : A.expr =
         let go = inv_of sp b in
         match e with
         | A.EVar v when v.A.txt = "state" -> A.EVar { v with A.txt = b }
         | A.EVar v when List.mem v.A.txt fields ->
           A.EField (A.EVar { v with A.txt = b }, v, v.A.span)
         | A.EApp ((A.EVar _ as hd), args, asp) -> A.EApp (hd, List.map go args, asp)
         | A.EApp (f, args, asp) -> A.EApp (go f, List.map go args, asp)
         | A.EField (r, n, fsp) -> A.EField (go r, n, fsp)
         | A.ETuple (es, tsp) -> A.ETuple (List.map go es, tsp)
         | A.ECon (c, es, csp) -> A.ECon (c, List.map go es, csp)
         | A.EAnnot (x, t, asp) -> A.EAnnot (go x, t, asp)
         | A.EIf (c, t, f, isp) -> A.EIf (go c, go t, go f, isp)
         | _ -> e
       in
       let inv_of sp b = inv_of sp b inv in
       let inv_ty sp b = A.TyRefine (A.TyCon (nm sp a, []), Some (nm sp b), inv_of sp b) in
       let shown = pred_str inv in
       let as_fn ~name ~sp ps body : A.fn_def =
         { A.fn_name = nm sp name; fn_vis = A.Private; fn_doc = None; fn_attrs = [];
           fn_ret_ty = Some (inv_ty sp "v");
           fn_clauses =
             [ { A.fc_params = List.map (fun p -> A.FPNamed p) ps; fc_guard = None; fc_body = body;
                 fc_span = sp; fc_params_span = sp } ];
           fn_bounds = []; fn_attr_args = []; fn_needs = None }
       in
       (* The context [visit_fn] gives a top-level function's return check:
          the module path reflection resolves user functions under (an
          invariant calling `not_137(count)` was an unreflectable skip
          without it), proved callee returns, and the scalar tail demand. *)
       let check ~headline ~what ~note fd =
         let saved_prefix = !Refine_post.lemma_prefix in
         Refine_post.lemma_prefix := ctx.modpath;
         Fun.protect ~finally:(fun () -> Refine_post.lemma_prefix := saved_prefix) @@ fun () ->
         with_post_subject
           { ps_headline = headline; ps_requires = "The invariant requires"; ps_what = what;
             ps_pred = shown; ps_note = note; ps_after = None; ps_rename = [] }
           (fun () ->
             with_tail_demand (tail_demand_impl ~root ctx defs) (fun () ->
                 with_post_lookup (postcond_of ctx defs) (fun () ->
                     ignore (Refine_post.check_fn_post_verdict ~root errctx ~statement_claims fd))))
       in
       let init_sp = March_typecheck.Typecheck.span_of_expr ad.A.actor_init in
       check
         ~headline:(Printf.sprintf "`%s`'s `init` does not establish its `@invariant`." a)
         ~what:(Printf.sprintf "`%s`'s `@invariant` `%s` at `init`" a shown)
         ~note:"The state `init` builds must satisfy the actor's `@invariant`."
         (as_fn ~name:(a ^ ".init") ~sp:init_sp
            (strip_params_refinements ad.A.actor_init_params) ad.A.actor_init);
       List.iter
         (fun (h : A.actor_handler) ->
           let m = h.A.ah_msg.A.txt in
           let enforced =
             Hashtbl.mem !handler_sigs m
             || Hashtbl.mem !handler_sigs (Refine_scope.handler_key a m) in
           let ps = if enforced then h.A.ah_params else strip_params_refinements h.A.ah_params in
           let sp = h.A.ah_msg.A.span in
           let state_p =
             { A.param_name = nm sp "state"; param_ty = Some (inv_ty sp "s");
               param_lin = A.Unrestricted } in
           check
             ~headline:
               (Printf.sprintf "`%s`'s handler `%s` does not preserve its `@invariant`." a m)
             ~what:(Printf.sprintf "`%s`'s `@invariant` `%s` after handler `%s`" a shown m)
             ~note:
               "Every handler must return a state satisfying the `@invariant`, given a \
                `state` that satisfies it."
             (as_fn ~name:(a ^ "." ^ m) ~sp (state_p :: ps) h.A.ah_body))
         ad.A.actor_handlers
     | _ -> ());
    (* (5) Handler guarantees, the two-state specs
       (todo 2026-11-06-two-state-specs; specs/lang/actors.md, "Handler
       guarantees").  `on Deposit(n) ensures state.balance ==
       old(state.balance) + n do … end` is stated exactly as (4) states the
       invariant: the handler as a function from the incoming `state` (and
       its parameters) to the state it returns, now under
       `{after : <Actor> | ens}`, and proved by [check_fn_post_verdict].  In
       the guarantee, `state` and the bare field names read the RETURNED
       state, and `old(e)` reads [e] of the incoming one, the handler's
       `state` parameter.  The `@invariant`, when there is one, is assumed of
       the incoming state, the same assumption (4) makes; a parameter of the
       message shadows a field of the same name.  Each guarantee is its own
       ledger row, `<Actor>.<Msg>.ensures`, beside (4)'s `<Actor>.<Msg>`. *)
    (if not !calls_only_walk then
       let a = aname.A.txt in
       let nm sp s = { A.txt = s; A.span = sp } in
       let fields = List.map (fun (f : A.field) -> f.A.fld_name.A.txt) ad.A.actor_state in
       let rec spec ?(ren = []) ~params ~cur ~before (e : A.expr) : A.expr =
         let go = spec ~ren ~params ~cur ~before in
         match e with
         | A.EApp (A.EVar o, [ x ], _) when o.A.txt = "old" -> spec ~ren ~params ~cur:before ~before x
         | A.EVar v when List.mem_assoc v.A.txt ren -> A.EVar { v with A.txt = List.assoc v.A.txt ren }
         | A.EVar v when v.A.txt = "state" -> A.EVar { v with A.txt = cur }
         | A.EVar v when List.mem v.A.txt fields && not (List.mem v.A.txt params) ->
           A.EField (A.EVar { v with A.txt = cur }, v, v.A.span)
         | A.EApp ((A.EVar _ as hd), args, asp) -> A.EApp (hd, List.map go args, asp)
         | A.EApp (f, args, asp) -> A.EApp (go f, List.map go args, asp)
         | A.EField (r, n, fsp) -> A.EField (go r, n, fsp)
         | A.ETuple (es, tsp) -> A.ETuple (List.map go es, tsp)
         | A.ECon (c, es, csp) -> A.ECon (c, List.map go es, csp)
         | A.EAnnot (x, t, asp) -> A.EAnnot (go x, t, asp)
         | A.EIf (c, t, f, isp) -> A.EIf (go c, go t, go f, isp)
         | _ -> e
       in
       (* The witness decoder reads the state record by its fields. *)
       if not (Hashtbl.mem Witness.record_fields a) then
         Hashtbl.replace Witness.record_fields a
           (List.map (fun (f : A.field) -> (f.A.fld_name.A.txt, f.A.fld_ty)) ad.A.actor_state);
       (* The incoming state's assumption: the invariant, read of `state`. *)
       let incoming sp =
         match ad.A.actor_invariant with
         | None ->
           (* Stated as a (trivial) record precondition all the same: a
              model over a refined record parameter is a counterexample
              ([check_post_stage]'s [scope_has_record]); over a bare one
              only an all-inputs refutation is. *)
           A.TyRefine (A.TyCon (nm sp a, []), Some (nm sp "s"), A.ELit (A.LitBool true, sp))
         | Some inv ->
           A.TyRefine (A.TyCon (nm sp a, []), Some (nm sp "s"),
                       spec ~params:[] ~cur:"s" ~before:"s" inv)
       in
       List.iter
         (fun (h : A.actor_handler) ->
           match h.A.ah_ensures with
           | None -> ()
           | Some ens ->
             let m = h.A.ah_msg.A.txt in
             let effects, state_guarantees = Refine_actor_effect.split ens in
             List.iter (fun clause ->
               let span = March_typecheck.Typecheck.span_of_expr clause in
               let verdict =
                 match Refine_actor_effect.check h.A.ah_params ~body:h.A.ah_body clause with
                 | Ok () -> Obligation.Proved
                 | Error (Unsupported (sp, why) | Mismatch (sp, why)) ->
                   if !strict_verified then
                     Err.error ~code:Err.Code.refinement_unverified errctx ~span:sp
                       (Printf.sprintf "cannot verify actor_effects on `%s.%s`: %s" a m why);
                   Obligation.Skipped (Obligation.Actor_effect_unproved why)
               in
               Obligation.record { span; callee = a ^ "." ^ m ^ ".effects"; predicate = "actor_effects";
                                   verdict; kind = Obligation.Postcondition; inst = None }) effects;
             match state_guarantees with
             | [] -> ()
             | first :: rest ->
             let ens_sp = March_typecheck.Typecheck.span_of_expr ens in
             let ens =
               if effects = [] then ens
               else List.fold_left (fun lhs rhs ->
                 A.EApp (A.EVar (nm ens_sp "&&"), [lhs; rhs], ens_sp)) first rest
             in
             let enforced =
               Hashtbl.mem !handler_sigs m
               || Hashtbl.mem !handler_sigs (Refine_scope.handler_key a m) in
             let ps = if enforced then h.A.ah_params else strip_params_refinements h.A.ah_params in
             let params = List.map (fun (p : A.param) -> p.A.param_name.A.txt) h.A.ah_params in
             (* The returned state's binder: any name the guarantee cannot
                mean (not a parameter, a field, or `state`). *)
             let rec fresh i =
               let b = if i = 0 then "after" else Printf.sprintf "after%d" i in
               if List.mem b params || List.mem b fields || b = "state" then fresh (i + 1) else b
             in
             let after = fresh 0 in
             let sp = h.A.ah_msg.A.span in
             (* A parameter named like a field: in a refinement over the
                state record a bare field name reads the field, so the
                parameter is renamed apart (`count` -> `count_arg`), in the
                guarantee and, by a `let`, at the head of the body. *)
             let taken = after :: "state" :: params @ fields in
             let ren =
               List.filter_map
                 (fun p ->
                   if not (List.mem p fields) then None
                   else
                     let rec pick i =
                       let c = if i = 0 then p ^ "_arg" else Printf.sprintf "%s_arg%d" p i in
                       if List.mem c taken then pick (i + 1) else c
                     in
                     Some (p, pick 0))
                 params
             in
             let ps =
               List.map
                 (fun (p : A.param) ->
                   match List.assoc_opt p.A.param_name.A.txt ren with
                   | Some n -> { p with A.param_name = { p.A.param_name with A.txt = n } }
                   | None -> p)
                 ps
             in
             let body =
               if ren = [] then h.A.ah_body
               else
                 A.EBlock
                   (List.map
                      (fun (o, n) ->
                        A.ELet
                          ( { A.bind_pat = A.PatVar (nm sp o); bind_ty = None; bind_lin = A.Unrestricted;
                              bind_expr = A.EVar (nm sp n) },
                            sp ))
                      ren
                    @ [ h.A.ah_body ],
                    sp)
             in
             let pred = spec ~ren ~params ~cur:after ~before:"state" ens in
             let state_p =
               { A.param_name = nm sp "state"; param_ty = Some (incoming sp);
                 param_lin = A.Unrestricted } in
             let fd : A.fn_def =
               { A.fn_name = nm ens_sp (a ^ "." ^ m ^ ".ensures"); fn_vis = A.Private; fn_doc = None;
                 fn_attrs = [];
                 fn_ret_ty = Some (A.TyRefine (A.TyCon (nm ens_sp a, []), Some (nm ens_sp after), pred));
                 fn_clauses =
                   [ { A.fc_params = List.map (fun p -> A.FPNamed p) (state_p :: ps); fc_guard = None;
                       fc_body = body; fc_span = ens_sp; fc_params_span = sp } ];
                 fn_bounds = []; fn_attr_args = []; fn_needs = None }
             in
             let shown = pred_str ens in
             (* The returned state, for the message: the counterexample's
                incoming state and arguments run through the body by the
                interpreter, uncharged (display only). *)
             let after_of model =
               let typed =
                 ("state", A.TyCon (nm sp a, []))
                 :: List.filter_map
                      (fun (p : A.param) -> Option.map (fun t -> (p.A.param_name.A.txt, t)) p.A.param_ty)
                      ps
               in
               if List.length typed <> 1 + List.length ps then None
               else
                 match Witness.decode_model ~params:typed ~model with
                 | None -> None
                 | Some binds ->
                   (match Witness.uncharged (fun () -> Witness.eval_classified ~bindings:binds body) with
                    | Witness.C_ret v -> Witness.render_value v
                    | _ -> None)
             in
             let saved_prefix = !Refine_post.lemma_prefix in
             Refine_post.lemma_prefix := ctx.modpath;
             Fun.protect ~finally:(fun () -> Refine_post.lemma_prefix := saved_prefix) @@ fun () ->
             with_post_subject
               { ps_headline =
                   Printf.sprintf "`%s`'s handler `%s` does not guarantee its `ensures`." a m;
                 ps_requires = "The handler guarantees";
                 ps_what = Printf.sprintf "`%s`'s guarantee `%s` of handler `%s`" a shown m;
                 ps_pred = shown;
                 ps_note =
                   "In `ensures`, `state` is the state the handler returns and `old(e)` is `e` \
                    of the state the message arrived with.";
                 ps_after = Some after_of;
                 ps_rename = List.map (fun (o, n) -> (n, o)) ren }
               (fun () ->
                 with_tail_demand (tail_demand_impl ~root ctx defs) (fun () ->
                     with_post_lookup (postcond_of ctx defs) (fun () ->
                     ignore (Refine_post.check_fn_post_verdict ~root errctx ~statement_claims fd)))))
         ad.A.actor_handlers);
    (* The @invariant predicate is evaluated at run time like any other
       expression, so obligations inside it count. *)
    Option.iter visit_expr ad.A.actor_invariant
  | A.DApp (app, _) ->
    visit_expr app.A.app_body;
    Option.iter visit_expr app.A.app_on_start;
    Option.iter visit_expr app.A.app_on_stop
  | A.DTest (t, _) -> visit_expr t.A.test_body
  | A.DSetup (e, _) | A.DSetupAll (e, _) -> visit_expr e
  | A.DDescribe (_, ds, _) -> visit_group ds
  (* ── Inert: these decl forms carry no expression an obligation can arise in.
     Named individually so adding a 25th form breaks the build here. ────── *)
  | A.DType _                (* type definitions: types only, no terms *)
  | A.DAlwaysLinearType _    (* likewise, plus a linearity marker *)
  | A.DSig _                 (* module signature: names and types only *)
  | A.DProtocol _            (* session type: message types, no bodies *)
  | A.DTransitions _         (* state-machine edges: names of fns declared elsewhere *)
  | A.DExtern _              (* FFI declarations: signatures, bodies live in C *)
  | A.DNeeds _               (* capability manifest: capability paths *)
  | A.DProofCap _            (* proof-capability declaration: a name *)
  | A.DOpts _                (* the `cap` directive itself, read above *)
  | A.DDeriving _            (* desugared into DImpl before this pass runs *)
  | A.DSatisfy _             (* likewise desugared into DImpl *)
  | A.DUse _                 (* import: read into [ctx.uses] above *)
  | A.DAlias _ -> ()         (* alias: read into [ctx.aliases] above *)

(* ── Leaving the stdlib's bodies out of the final walk ───────────────────
   Every program carries the whole stdlib, and the final walk visits every
   stdlib body only to file obligations and diagnostics at stdlib spans,
   which the driver never shows.  [walk_final] leaves a body out when the
   driver asks ([check_module]'s [?skip_stdlib_bodies]) and when nothing a
   later walk sees can change.  What one walked decl leaves for the next:

   - the fresh-constant numbering and the witness budget: per function
     ([with_fn_counters]), so a skipped body moves neither;
   - the obligation ledger and the diagnostics: a skipped body's entries are
     at its own (hidden) spans, and no walk reads another function's;
   - the VC cache: content-addressed, so a skipped body's lookups and stores
     touch only its own keys;
   - the residual-hint throttle [unverified_hinted], once per DECL LIST: a
     hidden decl's skip can silence a later decl's hint in the same list, so
     a hidden leaf is skipped only when no leaf the walk keeps follows it in
     its list.  Prelude is unwrapped into the entry module's own list, so
     its functions are always walked; so is everything before a derived impl
     (synthetic "<none>" spans, whose diagnostics the driver shows) in a
     stdlib module;
   - termination verdicts ([term_verdicts]) decide certificates: nothing at
     or before the last decl holding a metric site ([term_sites], today in
     stdlib/set.march) is skipped.

   Leaves are the decls that are not a [DMod] or [DDescribe], numbered in
   walk order; [walk_leaves] reproduces [visit_decls]'s traversal (a module
   opens a scope, a `describe` does not) and names each leaf's list.
   [skipped_bodies] counts what was left out (test_refinecheck,
   "stdlib-body-skip"). *)
let skipped_bodies = ref 0

let rec decl_hidden (hidden : string -> bool) (d : A.decl) : bool =
  let h (sp : A.span) = hidden sp.A.file in
  match d with
  | A.DFn (fd, sp) -> h sp && h fd.A.fn_name.A.span
  | A.DImpl (idf, sp) -> h sp && List.for_all (fun (_, (fd : A.fn_def)) -> h fd.A.fn_name.A.span) idf.A.impl_methods
  (* A module or `describe` has no body of its own (the driver wraps each
     stdlib file in a [DMod] with a dummy span): its decls decide. *)
  | A.DMod (_, _, ds, _) | A.DDescribe (_, ds, _) -> List.for_all (decl_hidden hidden) ds
  | A.DInterface (_, sp) | A.DLet (_, _, sp) | A.DActor (_, _, _, sp) | A.DApp (_, sp) | A.DTest (_, sp)
  | A.DSetup (_, sp) | A.DSetupAll (_, sp) ->
    h sp
  (* The forms [visit_decl] does nothing for. *)
  | A.DType _ | A.DAlwaysLinearType _ | A.DSig _ | A.DProtocol _ | A.DTransitions _ | A.DExtern _
  | A.DNeeds _ | A.DProofCap _ | A.DOpts _ | A.DDeriving _ | A.DSatisfy _ | A.DUse _ | A.DAlias _ ->
    true

(* [leaf i list ctx d] for every leaf, in walk order: [i] numbers the leaf,
   [list] the decl list (scope) it belongs to. *)
let walk_leaves (decls : A.decl list) (leaf : int -> int -> rctx -> A.decl -> unit) : unit =
  let idx = ref 0 and lists = ref 0 in
  let rec scope ctx ds =
    let l = !lists in
    incr lists;
    with_decl_scope ctx ds (fun ctx -> List.iter (one l ctx) ds)
  and one l ctx (d : A.decl) =
    match d with
    | A.DMod (name, _, ds, _) ->
      let modpath = if ctx.modpath = "" then name.A.txt else ctx.modpath ^ "." ^ name.A.txt in
      scope { ctx with modpath } ds
    | A.DDescribe (_, ds, _) -> List.iter (one l ctx) ds
    | _ ->
      let i = !idx in
      incr idx;
      leaf i l ctx d
  in
  scope rctx0 decls

(* [check_module]'s [?skip_stdlib_bodies] as the final walk applies it: off
   under an audit and the termination report/inference switches.  The same
   predicate opens the machine-wide VC tier ([Refine.shared_files]). *)
let final_hidden ~audit (skip_stdlib_bodies : (string -> bool) option) : (string -> bool) option =
  match skip_stdlib_bodies with
  | Some h when audit = None && (not !Refine_term.check_all) && (not !Refine_term.infer)
                && !Refine_term.infer_demand = None ->
    Some h
  | _ -> None

let walk_final ~root errctx defs ~(hidden : (string -> bool) option) (decls : A.decl list) : unit =
  skipped_bodies := 0;
  match hidden with
  | None -> visit_decls ~root errctx defs rctx0 decls
  | Some hidden ->
    let site_files = Hashtbl.fold (fun (sp : A.span) _ acc -> sp.A.file :: acc) !term_sites [] in
    let has_site d = not (decl_hidden (fun f -> not (List.mem f site_files)) d) in
    let last_site = ref (-1) in
    (* The last leaf each list keeps whatever happens: a visible one. *)
    let last_kept : (int, int) Hashtbl.t = Hashtbl.create 64 in
    walk_leaves decls (fun i l _ d ->
        if has_site d then last_site := i;
        if not (decl_hidden hidden d) then Hashtbl.replace last_kept l i);
    walk_leaves decls (fun i l ctx d ->
        let kept_after = match Hashtbl.find_opt last_kept l with Some k -> k > i | None -> false in
        let hid = decl_hidden hidden d in
        if i > !last_site && (not kept_after) && hid then incr skipped_bodies
        else Refine.with_stdlib_origin hid (fun () -> visit_decl ~root errctx defs ctx d))

(* =================================================================
   §22 Registration and stdlib-shape validation
   ================================================================= *)

(** Register ADT/record sorts for a list of declarations without running the full
    VC pass.  Called by [--check-migration] mode to prime the type tables before
    invoking [check_fn_post] on a synthesised migrate_state signature.

    Clears all tables first to avoid stale accumulation from prior calls.
    Must be called with the prior-version record decls (e.g. [RawRecord]) so
    that their selectors are available when check_post reflects field projections. *)
let register_types_for_check (decls : A.decl list) : unit =
  adt_ctors_clear ();
  Hashtbl.clear adt_arity;
  Hashtbl.clear ctor_field_sorts_poly;
  Hashtbl.clear ctor_field_sorts;
  Hashtbl.clear ctor_field_names;
  Hashtbl.clear actor_state_adts;
  Hashtbl.clear ctor_param_fields;
  Hashtbl.clear ctor_field_params;
  Hashtbl.clear ctor_field_joint;
  Hashtbl.clear ctor_decls;
  Hashtbl.clear ctor_source;
  Hashtbl.clear axiom_measures;
  Hashtbl.clear measure_base_cases;
  Hashtbl.clear measure_scalar_field_dep;
  Hashtbl.clear measure_preamble_sorts;
  Hashtbl.reset adt_decl_paths;
  Hashtbl.reset adt_canonical;
  registered_measures := [];
  measure_nonneg := [];
  Hashtbl.clear const_fns;
  Hashtbl.clear const_fn_rejected;
  measure_preamble := "";
  global_instance_names := [];
  Hashtbl.reset measure_axioms_by_symbol;
  type_preamble := "";
  register_builtin_adts ();
  register_adt_names decls;
  finalize_adt_canonical ();
  register_field_sorts decls;
  build_type_preamble ()

(** Entry point: check refinement preconditions across [m], emitting
    diagnostics into [errctx].  [root] is the project root for the VC cache. *)
(* Functions annotated `@[measure]` as (bare name, fn_def).

   Deliberately NOT module-qualified, unlike [register_adt_names]'s ADT
   sorts (see [adt_sort_name]'s comment): qualifying an ambiguous measure
   name to a single "preferred declarant" was tried and reverted — every
   call site sharing the bare spelling, INCLUDING THE LOSING DECLARANT'S OWN
   RECURSIVE CALLS, silently resolved to the winner's axioms, which can
   attach a heavy quantified preamble to a query that has nothing to do
   with it and made z3 grind for minutes on a small fixture (a
   global-preamble-attachment / z3-perf hazard, exactly the class of
   regression the per-query axiom design elsewhere in this file exists to
   avoid — see [measure_axioms_by_symbol]'s own comment). Excluding every
   duplicate-named measure from axiomatisation outright (below, under
   [measure_axioms]) is the variant proven safe so far; see
   specs/progress/2026-09-15-refine-sort-and-measure-names-unqualified.md. *)
(* Every function carrying `@[abstraction(..)]`, with its module path. *)
let rec collect_abstraction_fns ?(prefix = "") (decls : A.decl list) : (string * A.fn_def) list =
  List.concat_map
    (function
      | A.DFn (fd, _) when List.exists (String.starts_with ~prefix:"abstraction:") fd.A.fn_attrs ->
        [ (prefix, fd) ]
      | A.DMod (n, _, ds, _) ->
        collect_abstraction_fns ~prefix:(if prefix = "" then n.A.txt else prefix ^ "." ^ n.A.txt) ds
      | _ -> [])
    decls

let rec collect_measure_fns (decls : A.decl list) : (string * A.fn_def) list =
  List.concat_map
    (function
      | A.DFn (fd, _) when List.mem "measure" fd.A.fn_attrs -> [ (fd.A.fn_name.A.txt, fd) ]
      | A.DMod (_, _, ds, _) -> collect_measure_fns ds
      | _ -> [])
    decls

(* Decide whether `List.length` in THIS compilation unit is the stdlib list
   length — the only reading under which aliasing it to `len` is a true fact.
   See [list_length_is_stdlib].

   The gate is deliberately COARSE.  A precise answer needs the lexical
   [resolve_call] resolver, which [smt_of] does not have in scope; and the
   asymmetry of the two errors is total — over-suppressing costs a missed
   proof (silence, the status quo ante), under-suppressing costs a FALSE
   POSITIVE on correct code.  So anything that even looks like a competing
   `List.length` withdraws the alias for the whole module.

   It cannot key on the module PATH.  bin/main.ml prepends the whole stdlib —
   including `mod List` — into every module it checks, so "reject any `mod
   List`" would disable the feature in production.  And the outer `mod Q` is
   the [module_] record rather than a decl, so a nested `mod List do fn length`
   lands at path `List.length` too, exactly like the stdlib's: the two are
   indistinguishable by name alone.

   What separates them is the SOURCE FILE the definition came from, tested
   against the identity the CALLER supplied in [stdlib_source_files].  It must
   NOT be inferred from the path's shape: an earlier revision of this gate
   asked for a parent directory named `stdlib`, which

     - disabled the feature outright in an installed March, where `stdlib/dune`
       ships the sources to `<prefix>/share/march` (parent `march`), and under
       any `MARCH_STDLIB` pointing elsewhere; and
     - accepted ANY file path ending `stdlib/list.march`, so a vendored or
       forked `List` under `MARCH_LIB_PATH` was taken for the real one and
       re-opened the false positive it was written to close.

     - `mod Q do mod List do fn length … end end`  -> not a stdlib file -> suppress
     - a vendored `MARCH_LIB_PATH` `mod List`      -> not a stdlib file -> suppress
     - the stdlib's own, whatever the layout       -> stdlib file       -> allow
     - no `List` module at all (the unit tests)    -> no defs           -> allow

   `alias Foo as List` and `use Some.List` can also make the spelling denote
   someone else's function, so either withdraws the alias too. *)
(* [is_stdlib_source_file] itself lives in [Refine_encode], beside the
   [stdlib_source_files] ref it reads — the promotion gate in [Refine_call]
   needs the same predicate and sits upstream of this file.  The reasoning
   above is about WHY the test is an identity rather than a path pattern, and
   applies wherever it is called from. *)

(* ── Glob imports: LOOK instead of assuming ────────────────────────────────
   `import X` / `use X.*` can only make a spelling denote something else if X
   actually PROVIDES the competing member.  An earlier revision of both gates
   below withdrew on the mere presence of a glob, on the reasoning that it
   might carry anything.  That is not merely coarse, it is fatal: bin/main.ml
   prepends the whole stdlib into every compilation unit and both gates are
   unit-global, so the single `import Process` in `stdlib/system.march`
   withdrew every alias for EVERY March program ever compiled — the feature
   was inert in production, and only a REJECT witness could notice (a skip
   exits 0, exactly like a proof).

   So resolve the glob's target and ask.  Resolution is purely syntactic over
   the declarations of the compilation unit that was handed to us, which is
   all the module structure this pass has; whenever it cannot answer — the
   path names a module not present in the unit, or the search runs out of fuel
   — the answer is `true`, i.e. WITHDRAW, exactly as before.  Precision is
   only ever added where the contents are actually in hand.

   Direction of doubt is unchanged and non-negotiable: over-suppressing costs
   a missed proof (silence); under-suppressing puts a wrong fact in the
   assumption set, which makes violations EASIER to prove and reports correct
   code — a false positive, this pass's cardinal sin. *)

(* The segments of a module declaration's name.  `mod A.B.C do … end` parses
   to ONE `DMod` whose name is the dotted string "A.B.C" ([join_mod_path] in the
   parser), not three nested ones — and that is the shape of every library file
   on `MARCH_LIB_PATH` (`mod Depot.Query`, `mod Bastion.Crypto`, …). *)
let mod_name_segs (n : A.name) : string list = String.split_on_char '.' n.A.txt

(* The rest of [path] after the module named [n], when [n]'s segments are a
   prefix of it: `Some []` for an exact match, `None` when [n] is not on the
   path.  Matching one SEGMENT per `DMod` instead (the old rule) never matched
   a dotted declaration, so every glob import of a dotted module was
   "unresolvable" and withdrew the measure aliases program-wide. *)
let strip_mod_prefix (n : A.name) (path : A.name list) : A.name list option =
  let rec go segs (p : A.name list) =
    match segs, p with
    | [], rest -> Some rest
    | s :: segs', (seg : A.name) :: p' when s = seg.A.txt -> go segs' p'
    | _ -> None
  in
  go (mod_name_segs n) path

(* Walk [path] down through `mod` declarations from [root], dotted (`mod A.B`)
   or nested (`mod A do mod B`) alike.  Every declaration on the path counts,
   and their bodies are returned together: two `mod`s can reach the same path
   (a dotted one and a nested one, or a module split across declarations), and
   the callers ask whether ANY of them provides a competitor, so answering from
   the first match alone could miss one. *)
let find_module_decls (root : A.decl list) (path : A.name list) : A.decl list option =
  let rec descend ds = function
    | [] -> Some ds
    | path ->
      let hits =
        List.filter_map
          (function
            | A.DMod (n, _, ds', _) -> (
              match strip_mod_prefix n path with
              | Some rest -> descend ds' rest
              | None -> None)
            | _ -> None)
          ds
      in
      (match hits with [] -> None | hs -> Some (List.concat hs))
  in
  match path with [] -> None | _ -> descend root path

(* Does a glob import of the module at [path] bring a competitor into scope?

   [binds_decl] recognises a declaration of the target module that provides
   the thing (a nested `mod List`, a `fn string_byte_length`, …).  Only the
   target's OWN declarations count: March imports do not re-export.  Whatever
   the target itself imports — `import Y`, `use Y.*`, `use Y.List`,
   `alias Y.List as List` — binds names in the target's body only, and a glob
   import of the target never carries them along (measured 2026-12-07 on
   march a5ff423db; the `glob_no_reexport_chain` case in test_refinecheck.ml's
   length-alias suite pins the chain).  An earlier revision followed every `use`
   inside the target transitively "since we cannot be sure March does not
   re-export it", with a fuel of 4 whose exhaustion withdrew.  In a real
   program that fuel always ran out: library modules import each other in
   long chains (depot's `Message` alone), so one `import Depot.Query` anywhere
   on `MARCH_LIB_PATH` withdrew `List.length`'s alias for the whole program.
   Dropping the walk is sound even without the no-re-export fact: the member
   scan in [stdlib_member_defs_ok] already visits EVERY declaration in the
   unit, nested modules included, so any competitor a re-export chain could
   reach is seen there directly.  An unresolvable path still withdraws, as
   before. *)
let glob_import_competes ~(root : A.decl list) ~(unit_name : string)
    ~(binds_decl : A.decl -> bool) (path : A.name list) : bool =
  (* A path may be written relative to the unit's own module (`import
     System.Process` from inside `mod System`), whose declarations ARE the
     root list rather than a `DMod` within it. *)
  let resolve p =
    match find_module_decls root p with
    | Some ds -> Some ds
    | None -> (
      match p with
      | (hd : A.name) :: tl when hd.A.txt = unit_name -> find_module_decls root tl
      | _ -> None)
  in
  let rec provides ds =
    List.exists
      (fun d ->
        binds_decl d || match d with A.DDescribe (_, ds', _) -> provides ds' | _ -> false)
      ds
  in
  match resolve path with Some ds -> provides ds | None -> true

(* Is the qualified spelling `<md>.<fn>` still the standard library's own?
   Parameterised over the pair so the `List.length` and `String.byte_size`
   aliases share one gate rather than two that can drift apart.

   ── THE INVARIANT (shared with [bare_builtin_undefined]) ───────────────────
   Ask only: can this declaration make the spelling `<md>.<fn>` denote a
   function that is not the stdlib's?  Two ways — DEFINE a member named [fn]
   inside a module named [md], or REBIND the bare segment [md] to some other
   module.  Everything that can do either must be named here.

   An earlier revision asked instead "is this an `A.DFn` inside a `DMod`?" and
   ended its walk in a `| _ -> ()` wildcard.  A competing member defined as a
   module-level `let`, or declared in an `extern` block, was therefore
   invisible: the alias stayed on, `List.length` was equated with `len`, the
   dead branch under a contradictory guard was treated as reachable, and
   CORRECT code was reported — a false positive, the one error this pass must
   never make.  That is the identical hole [bare_builtin_undefined] had closed
   for the bare spelling and this gate never inherited; hence the match below
   is EXHAUSTIVE over [A.decl] with no wildcard, so a new declaration form is a
   compile error here rather than a silent hole.  The arms that do nothing say
   so by name, and each is a claim that that form can neither define a member
   nor rebind a module name; check it rather than trusting it.

   [mod_name] is the ENCLOSING module's own name.  The entry module's
   declarations are top-level rather than a `DMod` — and bin/main.ml strips the
   stdlib's `DMod List` whenever the entry module shadows it — so a file
   `mod List do fn length …` defines `List.length` with nothing nested to see.
   Starting the walk with `in_mod = true` when the names match closes that.

   That walk start is PINNED by `specs/lang/types/accept/t126_entry_module_
   shadows_list_length.march` (and `t127…string_byte_size` for the other
   alias), not by any unit fixture here — a string-parsed module has an empty
   [stdlib_source_files], so nothing in it can be told apart from the stdlib's
   own definitions.  The witness declares `length` as an `interface`/`impl`
   method pair on purpose: desugar's [strip_entry_self_qual] rewrites
   `List.length` to bare `length` when the entry module declares `length` as a
   `fn`, a `let` or (since 2026-07-30) an `extern`, so only the decl forms it
   does not rewrite (`impl`, `interface`) leave a qualified call site for this
   gate to matter at.  Revert this to `go false` and the corpus rejects `t126`
   with a false `len(ys) = 0`.

   The `A.DExtern` arm of the member scan below is pinned separately, by
   `accept/t139_nested_module_shadows_list_length_extern.march` — a NESTED
   `mod List` with a foreign `length`, whose module name [strip_entry_self_qual]
   does not touch.  Delete that arm and the corpus rejects `t139` with the same
   false `len(ys) = 0`.  Before 2026-07-30, `t126` covered both at once; it can
   no longer, because an entry-level extern member's call site is now stripped
   bare and never reaches the alias at all.

   Direction of doubt is always to SUPPRESS: a missed proof is silence, the
   status quo ante; a wrong fact in the assumption set is a false positive.

   Returns the verdict PLUS the span of the first competing declaration found,
   so a withdrawal can point at its cause instead of leaving the user to search
   the unit (which, with `MARCH_LIB_PATH`, may not even be their own code).
   The span is diagnostic-only — the boolean is computed exactly as before. *)
let stdlib_member_defs_ok ~(md : string) ~(fn : string) ~(mod_name : string)
    (decls : A.decl list) : bool * A.span option =
  let foreign = ref false in
  let rebound = ref false in
  let cause = ref None in
  let blame (sp : A.span) = if !cause = None then cause := Some sp in
  (* A member definition only competes if it did NOT come from the standard
     library's own sources — see [is_stdlib_source_file]. *)
  let defines in_mod (sp : A.span) b =
    if in_mod && b && not (is_stdlib_source_file sp.A.file) then begin
      foreign := true;
      blame sp
    end
  in
  let mentions_md xs = List.exists (fun (n : A.name) -> n.A.txt = md) xs in
  (* Does glob-importing the module at [path] put some other module under the
     bare name `<md>`?  A nested `mod <md>` or an `alias … as <md>` inside the
     target does; nothing else in it can. *)
  let glob_competes path =
    glob_import_competes ~root:decls ~unit_name:mod_name
      ~binds_decl:(function
        (* A dotted `mod A.<md>` or `mod <md>.B` inside the target may also
           put a module under the bare name `<md>`; count any segment. *)
        | A.DMod (n, _, _, _) -> List.mem md (mod_name_segs n)
        | A.DAlias (a, _) -> a.A.alias_name.A.txt = md
        | _ -> false)
      path
  in
  (* A `use`/`alias` competes for the bare name `<md>` on the same terms a
     member definition does: only when it is the PROGRAM's, not the standard
     library's.  Without this the exclusion was asymmetric — [defines] already
     ignored stdlib spans — and one `import` added inside stdlib withdrew the
     alias for every program compiled with that stdlib.

     That happened: #112 added `import Process` to stdlib/system.march to
     dedupe System.ProcessResult.  It is a glob (`UseAll`), which an earlier
     revision of this scan treated as "could carry a nested module named
     List", so `List.length` stopped being recognised as the stdlib's and
     every `{List(a) | len(_) > 0}` contract silently stopped being enforced —
     caught only by specs/lang/types/reject/t117, whose whole purpose is to
     notice the alias going missing.

     Scoping makes this sound beyond the stdlib case: an import inside
     `mod System` binds names in System's body, not in the module being
     checked.  This stays conservative for user code and only stops the
     stdlib's own internals from speaking for the program.

     ── WHY THIS COMPOSES WITH [glob_competes] ─────────────────────────────
     The two guards were written independently for the same bug and are kept
     BOTH, conjoined: a glob withdraws only when it is the program's own AND
     its target provably provides a competitor.  That is sound for the reason
     any intersection of over-approximations is.  Write C for "this
     declaration really can make `<md>` denote a non-stdlib module".  The
     span rule is sound, i.e. C ⟹ ¬is_stdlib_source_file; the resolution rule
     is sound, i.e. C ⟹ glob_competes (unresolvable answers `true`).  Hence
     C ⟹ both, so anything that really competes still withdraws, and the two
     only ever subtract cases where at least one of them has a proof that
     nothing competes.  Neither can license the other into missing a genuine
     competitor, because neither weakens the other's test — they are ANDed,
     not substituted. *)
  let rebinds (sp : A.span) b =
    if b && not (is_stdlib_source_file sp.A.file) then begin
      rebound := true;
      blame sp
    end
  in
  (* ── The UseSingle narrowing (Task 9, 2026-07-31): LOOK, don't assume ────
     `use X.<md>` used to withdraw purely syntactically on its last path
     segment, while the two glob forms already RESOLVE their target and check
     it.  Measured cost (MARCH_LIB_PATH fixture, obligation-ledger report):
     one nested `use Extras.Deep.List` in a dependency module — whose target
     had NO `length` member at all — flipped an entry program's obligation
     from `1 proved` to `1 skipped (alias-withdrawn)`, program-wide.

     [use_target_provides] answers: can the module at [path] provide a member
     named [fn]?  If it provably cannot, rebinding the bare segment `<md>` to
     it cannot make `<md>.<fn>` denote a non-stdlib function at ANY call site
     — the spelling either fails to resolve through that binding (a typecheck
     error, not a wrong refinement fact) or resolves elsewhere, and any
     elsewhere that competes is some OTHER declaration this walk still sees.
     The argument deliberately does NOT rest on resolver semantics (scoping,
     shadowing order): it only needs "a module provides no `<fn>` ⟹ member
     lookup of `<fn>` in it finds nothing", so the resolve_call step-ordering
     hole filed in specs/todos.md is neither consulted nor widened.

     Fail-closed edges, each an over-approximation:
       - resolution considers EVERY module scope of the unit and ALL matches
         (duplicate paths, enclosing-relative spellings), withdrawing if ANY
         match provides — which resolution the real resolver would pick is
         exactly the question this pass cannot answer;
       - nothing resolves ⇒ withdraw, as the glob forms always have;
       - "provides" counts every member-capable decl form the [defines] scan
         counts (fn, let-bound, extern, interface/impl — the latter two the
         same deliberate over-approximation documented on the member arms
         below), PLUS the target's own use-forms: a `use Y.{<fn>}` or an
         unenumerable glob inside the target may re-export the member, so
         both count as providing (glob fuel exhaustion ⇒ provides).

     Note the residual duty is small by construction: a target that provides
     `<fn>` via a DIRECT member decl is a `mod <md>` carrying that member,
     which the [defines] scan withdraws independently — so this check alone
     stands guard over the re-export and unresolvable shapes, and an
     under-count in the member forms here is still backstopped there.
     DAlias/UseNames stay unconditionally withdrawing: no measured cost
     implicated them, and each narrowing in this gate must pay its own way. *)
  let use_target_provides (path : A.name list) : bool =
    let member = function
      | A.DFn (fd, _) -> fd.A.fn_name.A.txt = fn
      | A.DLet (_, b, _) -> List.mem fn (pat_binders b.A.bind_pat)
      | A.DExtern (ed, _) ->
        List.exists (fun (f : A.extern_fn) -> f.A.ef_name.A.txt = fn) ed.A.ext_fns
      | A.DInterface (idf, _) ->
        List.exists
          (fun (m : A.method_decl) -> m.A.md_name.A.txt = fn)
          idf.A.iface_methods
      | A.DImpl (idf, _) ->
        List.exists (fun ((mn : A.name), _) -> mn.A.txt = fn) idf.A.impl_methods
      | _ -> false
    in
    let mentions_fn xs = List.exists (fun (n : A.name) -> n.A.txt = fn) xs in
    (* Every decl-list scope in the unit: the root, and the body of every
       (arbitrarily nested) module.  `describe` blocks do not open a scope. *)
    let scopes =
      let rec go acc ds =
        List.fold_left
          (fun acc d ->
            match d with
            | A.DMod (_, _, ds', _) -> go (ds' :: acc) ds'
            | A.DDescribe (_, ds', _) -> go acc ds'
            | _ -> acc)
          acc ds
      in
      go [ decls ] decls
    in
    (* All decl-lists reachable by [p] from scope [ds] — every matching module
       per segment, describe blocks flattened at each level. *)
    let rec descend_all ds p =
      match p with
      | [] -> [ ds ]
      | _ :: _ ->
        let rec at_level acc = function
          | [] -> acc
          (* Dotted declarations match by prefix ([strip_mod_prefix]). *)
          | A.DMod (n, _, ds', _) :: tl -> (
            match strip_mod_prefix n p with
            | Some rest' -> at_level (descend_all ds' rest' @ acc) tl
            | None -> at_level acc tl)
          | A.DDescribe (_, ds', _) :: tl -> at_level (at_level acc ds') tl
          | _ :: tl -> at_level acc tl
        in
        at_level [] ds
    in
    let resolve_all p =
      let direct = List.concat_map (fun s -> descend_all s p) scopes in
      (* A path may be written relative to the unit's own module, whose
         declarations are the root list rather than a `DMod` within it. *)
      match p with
      | (hd : A.name) :: (_ :: _ as tl) when hd.A.txt = mod_name ->
        direct @ List.concat_map (fun s -> descend_all s tl) scopes
      | _ -> direct
    in
    let rec provides fuel ds =
      List.exists
        (fun d ->
          member d
          ||
          match d with
          | A.DDescribe (_, ds', _) -> provides fuel ds'
          | A.DUse (u, _) -> (
            match u.A.use_sel with
            (* `use A.B` binds the MODULE B, not B's members — but a
               lowercase last segment is a shape we do not understand, so
               count it as providing rather than reason about it. *)
            | A.UseSingle -> (
              match List.rev u.A.use_path with
              | last :: _ -> last.A.txt = fn
              | [] -> false)
            | A.UseNames xs -> mentions_fn xs
            | A.UseExcept xs -> (not (mentions_fn xs)) && glob fuel u.A.use_path
            | A.UseAll -> glob fuel u.A.use_path)
          | _ -> false)
        ds
    and glob fuel p =
      if fuel <= 0 then true
      else
        match resolve_all p with
        | [] -> true
        | ms -> List.exists (provides (fuel - 1)) ms
    in
    match resolve_all path with
    | [] -> true
    | ms -> List.exists (provides 4) ms
  in
  let rec go in_mod ds =
    List.iter
      (function
        (* ── Can define `<md>.<fn>` ──────────────────────────────────────── *)
        | A.DFn (fd, sp) -> defines in_mod sp (fd.A.fn_name.A.txt = fn)
        (* `let length = fn xs -> …` is a member exactly like `fn length`. *)
        | A.DLet (_, b, sp) -> defines in_mod sp (List.mem fn (pat_binders b.A.bind_pat))
        (* An `extern` block declares its functions as members of the module
           that encloses it. *)
        | A.DExtern (ed, sp) ->
          defines in_mod sp
            (List.exists (fun (f : A.extern_fn) -> f.A.ef_name.A.txt = fn) ed.A.ext_fns)
        (* Interface/impl methods are counted as a DELIBERATE OVER-APPROXIMATION.
           They are NOT actually reachable under the declaring module's
           qualified spelling — `Bar.greet(1)` fails `unbound variable` for a
           nested module and the entry module alike, because a method resolves
           through interface dispatch rather than module member lookup (measured
           2026-07-30; see the residual in `specs/todos.md`).  An earlier
           revision of this comment asserted the opposite as fact.

           The arms stay anyway, because this gate's policy is suppress-on-doubt:
           over-counting a competitor costs a lost proof (silence), while
           under-counting puts a wrong fact in the assumption set and reports
           correct code — the cardinal sin here.  Do NOT "fix" this by deleting
           the arms: `accept/t126`/`t127` now depend on them, and see the
           coupling note on that residual before changing either. *)
        | A.DInterface (idf, sp) ->
          defines in_mod sp
            (List.exists
               (fun (m : A.method_decl) -> m.A.md_name.A.txt = fn)
               idf.A.iface_methods)
        | A.DImpl (idf, sp) ->
          defines in_mod sp
            (List.exists (fun ((mn : A.name), _) -> mn.A.txt = fn) idf.A.impl_methods)
        (* ── Rebinds the bare segment `<md>` ─────────────────────────────── *)
        | A.DAlias (a, sp) -> rebinds sp (a.A.alias_name.A.txt = md)
        | A.DUse (u, sp) ->
          (* Four selector forms, all of which can put some other module under
             the bare name `<md>`:
               `use X.<md>`            — UseSingle, the path's last segment
               `import X.{<md>, …}`    — UseNames (its list admits upper names)
               `import X`              — UseAll, a glob that can carry a
                                         nested module named `<md>`
               `import X, except: [_]` — UseExcept, ditto unless `<md>` is
                                         excluded. *)
          (match u.A.use_sel with
           (* UseSingle RESOLVES its target and asks whether it can provide
              the member, instead of assuming so from the segment name — see
              [use_target_provides] above for the measurement and the
              soundness argument.  Unresolvable ⇒ withdraw, as before. *)
           | A.UseSingle ->
             rebinds sp
               (match List.rev u.A.use_path with
                | last :: _ :: _ ->
                  last.A.txt = md && use_target_provides u.A.use_path
                | _ -> false)
           | A.UseNames xs -> rebinds sp (mentions_md xs)
           (* The two glob forms RESOLVE their target and look for a module
              named `<md>` rather than assuming one — see
              [glob_import_competes].  Unresolvable ⇒ withdraw, as before.
              [rebinds] then adds the stdlib-span exclusion on top. *)
           | A.UseExcept xs ->
             rebinds sp ((not (mentions_md xs)) && glob_competes u.A.use_path)
           | A.UseAll -> rebinds sp (glob_competes u.A.use_path))
        (* ── Contains declarations; recurse ──────────────────────────────── *)
        (* A dotted `mod Q.<md>` is the same module as a `mod <md>` nested in
           `mod Q`, so its members compete exactly as the nested one's do: key
           on the LAST segment, not the whole dotted name (which never equals
           a bare `<md>` once dotted). *)
        | A.DMod (name, _, ds, _) ->
          go (match List.rev (mod_name_segs name) with last :: _ -> last = md | [] -> false) ds
        (* A `describe` block does not open a module scope of its own, so its
           declarations sit at the enclosing module's level. *)
        | A.DDescribe (_, ds, _) -> go in_mod ds
        (* ── Can neither define `<md>.<fn>` nor rebind `<md>` ────────────── *)
        (* Types and their constructors: constructors are capitalised, so they
           cannot collide with the lowercase `length`/`byte_size`. *)
        | A.DType _ | A.DAlwaysLinearType _ | A.DTransitions _
        (* Capitalised entities in their own namespaces; none of them is a
           module that the bare segment `<md>` could resolve to. *)
        | A.DActor _ | A.DProtocol _ | A.DSig _ | A.DApp _
        (* Desugared into `DImpl` before this pass runs; handled above. *)
        | A.DDeriving _ | A.DSatisfy _
        (* Capability/compiler directives — no bindings at all. *)
        | A.DNeeds _ | A.DProofCap _ | A.DOpts _
        (* Test bodies bind only within themselves. *)
        | A.DTest _ | A.DSetup _ | A.DSetupAll _ -> ())
      ds
  in
  go (mod_name = md) decls;
  (((not !foreign) && not !rebound), !cause)

let list_length_defs_ok ~(mod_name : string) (decls : A.decl list) : bool * A.span option =
  stdlib_member_defs_ok ~md:"List" ~fn:"length" ~mod_name decls

let string_byte_size_defs_ok ~(mod_name : string) (decls : A.decl list) :
    bool * A.span option =
  stdlib_member_defs_ok ~md:"String" ~fn:"byte_size" ~mod_name decls

(* Does any binding construct inside [e] bind [name]?  BINDER positions only —
   an ordinary `string_byte_length(t)` CALL mentions the name without binding
   it, so [expr_mentions] (which counts every occurrence) is the wrong tool
   here: it would report the very uses this alias exists to serve.

   [iter_all] supplies the structure-agnostic descent, so a new expression form
   is covered as soon as it appears in [children]; this match only has to name
   the forms that BIND.

   Returns the SPAN of the first binder found rather than a bare boolean: the
   `cap verified` diagnostic points the user at the binding that withdrew the
   alias, and "somewhere in this unit" is not actionable when the unit spans a
   `MARCH_LIB_PATH` dependency.  The predicate [expr_binds_name] below is this
   function's `<> None`, so the two cannot drift. *)
let expr_binder_span (name : string) (e : A.expr) : A.span option =
  let found = ref None in
  let is n = n = name in
  let param (p : A.param) = is p.A.param_name.A.txt in
  iter_all
    (fun e ->
      if !found = None then
        let here =
          match e with
          | A.ELam (ps, _, sp) -> if List.exists param ps then Some sp else None
          | A.ELetFn (n, ps, _, _, sp) ->
            if is n.A.txt || List.exists param ps then Some sp else None
          | A.ELet (b, sp) ->
            if List.exists is (pat_binders b.A.bind_pat) then Some sp else None
          | A.ELetQ (p, _, _, sp) | A.ELetStar (p, _, _, sp) ->
            if List.exists is (pat_binders p) then Some sp else None
          | A.EMatch (_, brs, sp) ->
            if
              List.exists
                (fun (br : A.branch) -> List.exists is (pat_binders br.A.branch_pat))
                brs
            then Some sp
            else None
          | _ -> None
        in
        if here <> None then found := here)
    e;
  !found

let expr_binds_name (name : string) (e : A.expr) : bool =
  expr_binder_span name e <> None

(* Is the BARE name [name] still the compiler builtin?  There is no stdlib
   March definition of `string_byte_length` to identify (it is an intrinsic),
   so unlike [stdlib_member_defs_ok] there is no allow-because-stdlib case:
   any binding of the name is a competing one.

   Deliberately coarse — it does not ask whether the binding is actually in
   scope at the call, because the errors are asymmetric (over-suppress = a lost
   proof; under-suppress = a FALSE POSITIVE) and the precise answer needs a
   lexical resolver this pass does not have here.  A glob `use X.*` (or an
   `except:` list that does not exclude the name) can import an arbitrary
   `string_byte_length`, so both count as taking it.

   ── THE INVARIANT ──────────────────────────────────────────────────────────
   Scan every construct that can BIND [name] into a scope some `DFn` body can
   see.  That is strictly LARGER than the set the checker descends into, and
   conflating the two is how this gate has been wrong twice:

     - round 1 scanned declaration forms only, missing a `let`/parameter
       binding INSIDE a `DFn` body;
     - round 2 argued the scanned set "is exactly [visit_decls]'s", which is
       the wrong invariant even though the sentence was true.  [visit_decls]
       recurses into `DFn`/`DMod` alone — but a module-level `DLet` is never
       DESCENDED INTO and still BINDS the name for every sibling `DFn`, which
       is precisely where obligations are raised.  Both misses were the same
       failure: a real shadowing left the alias active, so a dead `== 0`
       branch was treated as reachable and a correct program was reported.

   So do not reason about where bodies are visited.  Ask only: can this
   construct put the name in scope for a checked body?  Two consequences —
   this walks expression binders via [expr_binds_name] (round 1), and the
   match below is EXHAUSTIVE over [A.decl] with no wildcard, so a new
   declaration form is a compile error here rather than a silent hole (round
   2).  The arms that do nothing say so by name, and each is a claim that that
   form cannot bind a bare value name; check it rather than trusting it. *)
let bare_builtin_undefined ?(mod_name = "") (name : string) (decls : A.decl list) :
    bool * A.span option =
  let taken = ref false in
  let cause = ref None in
  (* [sp] is the best location we have for this binder; the FIRST one recorded
     wins, so the reported cause is stable under list order. *)
  let take (sp : A.span) b =
    if b then begin
      taken := true;
      if !cause = None then cause := Some sp
    end
  in
  (* A binder found INSIDE an expression knows its own span, which is far more
     useful than the enclosing declaration's. *)
  let take_in (sp : A.span) e =
    match expr_binder_span name e with Some s -> take s true | None -> ignore sp
  in
  let named xs = List.exists (fun (n : A.name) -> n.A.txt = name) xs in
  (* Does glob-importing the module at [path] bring a member called [name]
     into scope?  Only a value DECLARATION of that name in the target does —
     a nested module's members are not glob-imported along with it. *)
  let glob_competes path =
    glob_import_competes ~root:decls ~unit_name:mod_name
      ~binds_decl:(function
        | A.DFn (fd, _) -> fd.A.fn_name.A.txt = name
        | A.DLet (_, b, _) -> List.mem name (pat_binders b.A.bind_pat)
        | A.DExtern (ed, _) ->
          List.exists (fun (f : A.extern_fn) -> f.A.ef_name.A.txt = name) ed.A.ext_fns
        | A.DInterface (idf, _) ->
          List.exists
            (fun (m : A.method_decl) -> m.A.md_name.A.txt = name)
            idf.A.iface_methods
        | A.DImpl (idf, _) ->
          List.exists (fun ((mn : A.name), _) -> mn.A.txt = name) idf.A.impl_methods
        | _ -> false)
      path
  in
  let fn_def_takes (sp : A.span) (fd : A.fn_def) =
    take fd.A.fn_name.A.span (fd.A.fn_name.A.txt = name);
    List.iter
      (fun (c : A.fn_clause) ->
        take sp (List.mem name (List.concat_map fnparam_binders c.A.fc_params));
        (* A default-value expression is a binder site too (it can carry a
           lambda), and [fc_params] holds it outside the body. *)
        List.iter
          (function
            | A.FPDefault (_, d) -> take_in sp d
            | A.FPNamed _ | A.FPPat _ -> ())
          c.A.fc_params;
        (match c.A.fc_guard with Some g -> take_in sp g | None -> ());
        take_in sp c.A.fc_body)
      fd.A.fn_clauses
  in
  let rec go ds =
    List.iter
      (function
        (* ── Binds a bare value name ─────────────────────────────────────── *)
        | A.DFn (fd, sp) -> fn_def_takes sp fd
        (* A module-level `let` is never descended into by [visit_decls], yet it
           binds the name for every sibling `DFn` body — the round-2 hole. *)
        | A.DLet (_, b, sp) ->
          take sp (List.mem name (pat_binders b.A.bind_pat));
          take_in sp b.A.bind_expr
        (* An `extern` block declares its functions under their bare names. *)
        | A.DExtern (ed, sp) ->
          take sp
            (List.exists (fun (f : A.extern_fn) -> f.A.ef_name.A.txt = name) ed.A.ext_fns)
        (* Interface METHODS are called by bare name and dispatched on the
           argument's type, so a method of this name takes the spelling; a
           default body is a binder site as well. *)
        | A.DInterface (idf, sp) ->
          List.iter
            (fun (m : A.method_decl) ->
              take m.A.md_name.A.span (m.A.md_name.A.txt = name);
              match m.A.md_default with Some d -> take_in sp d | None -> ())
            idf.A.iface_methods
        | A.DImpl (idf, sp) ->
          List.iter
            (fun ((mn : A.name), (fd : A.fn_def)) ->
              take mn.A.span (mn.A.txt = name);
              fn_def_takes sp fd)
            idf.A.impl_methods
        | A.DAlias (a, sp) -> take sp (a.A.alias_name.A.txt = name)
        | A.DUse (u, sp) ->
          (match u.A.use_sel with
           (* A glob takes the name only if its target actually defines it —
              see [glob_import_competes].  Unresolvable ⇒ take, as before. *)
           | A.UseAll -> take sp (glob_competes u.A.use_path)
           | A.UseExcept xs -> take sp ((not (named xs)) && glob_competes u.A.use_path)
           | A.UseNames xs -> take sp (named xs)
           (* `use A.B` binds the MODULE `B`, never a bare value name. *)
           | A.UseSingle -> ())
        (* ── Contains declarations; recurse ──────────────────────────────── *)
        | A.DMod (_, _, ds, _) | A.DDescribe (_, ds, _) -> go ds
        (* ── Cannot bind a bare value name ───────────────────────────────── *)
        (* Types and their constructors: March constructors are capitalised, so
           they cannot collide with a lowercase builtin, and they are `ECon`
           rather than `EVar` at the call anyway. *)
        | A.DType _ | A.DAlwaysLinearType _ | A.DTransitions _
        (* Named, capitalised entities with their own namespace. *)
        | A.DActor _ | A.DProtocol _ | A.DSig _ | A.DApp _
        (* Desugared into `DImpl` before this pass runs; handled above. *)
        | A.DDeriving _ | A.DSatisfy _
        (* Capability/compiler directives — no value bindings at all. *)
        | A.DNeeds _ | A.DProofCap _ | A.DOpts _
        (* Test bodies bind only within themselves, and no obligation raised in
           a sibling `DFn` can see those bindings. *)
        | A.DTest _ | A.DSetup _ | A.DSetupAll _ -> ())
      ds
  in
  go decls;
  (not !taken, !cause)

(* =================================================================
   §23 Entry point: check_module
   ================================================================= *)

(* [measure_axioms] (default true) gates the whole measure-axiom machinery —
   datatype modelling, recursion-equation axioms, AND the M-b soundness gate (the
   gate exists to keep those axioms sound, so with axioms off it has no purpose).
   With it off, measures reflect purely symbolically (the pre-M-a behaviour:
   sound, no quantifiers, no datatype theory), an escape hatch for the per-query
   cost of quantified/datatype reasoning.  It changes only diagnostics, never the
   compiled artifact, so it is not part of the CAS cache key. *)

(* ── Proved element returns (2026-09-18 plan, Phase 1) ──────────────────
   A function's declared container return (`: List({Int | p})`) becomes a
   fact at its call sites ([declared_elem_return]) only once every one of its
   tails was PROVED to meet it — the element-flow counterpart of
   [gate_unverified_posts].  Each candidate is walked by the ordinary
   [visit_fn] in a scratch ledger with a throwaway error context, so the
   rounds report nothing and leave the real ledger, the hint throttle and
   `cap verified`'s cell exactly as they found them.  Rounds repeat while a
   round proves something new: a function whose tail calls another
   candidate proves once that candidate has.  A cycle proves nothing (no
   candidate may assume its own contract here). *)
(* Does [fd] declare an element return?  Read under [fd]'s own abstract
   refinements, so a `List({a | p(_)})` return counts — it is a slot only
   inside its declaring definition ([abstract_tyvar_slot]). *)
let has_elem_return (fd : A.fn_def) : bool =
  let saved = !current_abstracts in
  current_abstracts := Refine_abstract.names ~is_known:known_predicate_fn fd;
  Fun.protect ~finally:(fun () -> current_abstracts := saved)
    (fun () -> ret_elems_of_ty fd.A.fn_ret_ty <> None)

let gate_elem_returns ~root defs (decls : A.decl list) : unit =
  let candidates = ref [] in
  let rec collect (ctx : rctx) decls =
    let ctx =
      List.fold_left
        (fun ctx d ->
          match d with
          | A.DAlias (ad, _) -> { ctx with aliases = (ad.A.alias_name.A.txt, dotted ad.A.alias_path) :: ctx.aliases }
          | A.DUse (ud, _) -> { ctx with uses = (dotted ud.A.use_path, ud.A.use_sel, ctx.modpath) :: ctx.uses }
          | _ -> ctx)
        ctx decls
    in
    List.iter
      (function
        | A.DFn (fd, _) when has_elem_return fd ->
          let key = if ctx.modpath = "" then fd.A.fn_name.A.txt else ctx.modpath ^ "." ^ fd.A.fn_name.A.txt in
          (* An `@[assume]`d element return is taken on trust (§7.2), never
             proved: its body is not walked for it. *)
          if is_assumed fd then begin
            if Proof_trust.allow Proof_trust.Assumed_return key fd.A.fn_name.A.span then
              Hashtbl.replace elem_ret_assumed key ()
          end
          else candidates := (key, ctx, fd) :: !candidates
        | A.DMod (name, _, ds, _) ->
          collect { ctx with modpath = (if ctx.modpath = "" then name.A.txt else ctx.modpath ^ "." ^ name.A.txt) } ds
        | _ -> ())
      decls
  in
  collect rctx0 decls;
  let proves (_, ctx, (fd : A.fn_def)) =
    Refine.with_origin (fn_files fd) @@ fun () ->
    let saved_strict = !strict_verified and saved_hinted = !unverified_hinted in
    Fun.protect
      ~finally:(fun () ->
        strict_verified := saved_strict;
        unverified_hinted := saved_hinted)
      (fun () ->
        with_proof_scratch @@ fun () ->
        Obligation.with_scratch (fun () ->
            Obligation.reset ();
            strict_verified := false;
            visit_fn ~root (Err.create ()) defs ctx fd;
            !last_elem_return_proved))
  in
  let proves c =
    gating_elem_returns := true;
    Fun.protect ~finally:(fun () -> gating_elem_returns := false) (fun () -> proves c)
  in
  let rec rounds todo =
    let proved, rest = List.partition proves todo in
    List.iter (fun (key, _, _) -> Hashtbl.replace elem_ret_proved key ()) proved;
    if proved <> [] && rest <> [] then rounds rest
  in
  rounds (List.rev !candidates)

(* [stdlib_files]: the source files the caller loaded as the standard library.
   Only used to decide whether a `List.length` / `String.byte_size` in scope is
   the real one — see [stdlib_source_files].  (The bare `string_byte_length`
   alias does not consult it: that name is a compiler builtin with no stdlib
   definition, so any definition of it is competing by construction.)

   Omitting it does NOT disable the `List.length` alias.  It makes the answer
   "no file is the stdlib's", which matters only when a competing
   `List.length` definition is actually in scope: with none present — the case
   for every string-parsed test fixture — [list_length_defs_ok] finds nothing
   foreign and the alias stays enabled.  So the default is safe in the sense
   that no non-stdlib definition can ever be mistaken for the stdlib's, not in
   the sense that it turns the feature off. *)
(* ── Unknown attribute names (termination design D6) ─────────────────────
   An attribute the compiler does not know is otherwise accepted in silence,
   so `@[decrease(n)]` would look like a metric that found nothing.  These are
   every `fn` attribute some pass reads (the name before a `:` payload). *)
let known_fn_attributes =
  [ "abstraction"; "assume"; "by_reduction"; "symbolic"; "decreases"; "deprecated"; "diverges"; "ghost"; "kernel"; "lemma"; "local_delivery"; "measure"; "needs_var"; "net_dest"; "no_alloc"; "no_warn_race"; "no_warn_recursion"; "opaque"; "reflect"; "scoped_param"; "stdlib_internal"; "trusted";
    "trusted_linear"; "vectorize" ]

(* Levenshtein distance, for the did-you-mean. *)
let edit_distance (a : string) (b : string) : int =
  let la = String.length a and lb = String.length b in
  let d = Array.make_matrix (la + 1) (lb + 1) 0 in
  for i = 0 to la do d.(i).(0) <- i done;
  for j = 0 to lb do d.(0).(j) <- j done;
  for i = 1 to la do
    for j = 1 to lb do
      let c = if a.[i - 1] = b.[j - 1] then 0 else 1 in
      d.(i).(j) <- min (min (d.(i - 1).(j) + 1) (d.(i).(j - 1) + 1)) (d.(i - 1).(j - 1) + c)
    done
  done;
  d.(la).(lb)

(* ── Lemmas (reflection design §4) ─────────────────────────────────────── *)

(** Every `@[lemma]` function of [decls], nested modules included. *)
let rec lemma_fns (ds : A.decl list) : A.fn_def list =
  List.concat_map
    (function
      | A.DFn (fd, _) when List.mem "lemma" fd.A.fn_attrs -> [ fd ]
      | A.DMod (_, _, inner, _) -> lemma_fns inner
      | _ -> [])
    ds

(** Every `@[lemma]` of [decls] with its module-qualified name. *)
let rec lemma_fns_q ?(prefix = "") (ds : A.decl list) : (string * A.fn_def) list =
  List.concat_map
    (function
      | A.DFn (fd, _) when List.mem "lemma" fd.A.fn_attrs -> [ (prefix ^ fd.A.fn_name.A.txt, fd) ]
      | A.DMod (n, _, inner, _) -> lemma_fns_q ~prefix:(prefix ^ n.A.txt ^ ".") inner
      | _ -> [])
    ds

(** The last module's lemmas for the LSP key (§7.2, phase 2): (declaring
    file, qualified name, digest of the theorem and body, admitted), and
    the ones a call in the module reaches. *)
let lemma_rows : (string * string * string * bool) list ref = ref []

let lemma_called : (string * string) list ref = ref []

(** The last module's VALID lemmas (no L1-L5 error), each with its qualified
    name and whether it was admitted; read by [Lemma_test]. *)
let lemma_defs : (string * A.fn_def * bool) list ref = ref []

(** L1: a lemma's declared result is [{Unit | P}] with [P] not mentioning
    the unit value; [Ok (binder, P)], or [Error why]. *)
let lemma_post (fd : A.fn_def) : (string * A.expr, string) result =
  match fd.A.fn_ret_ty with
  | Some (A.TyRefine (base, binder, pred)) when Refine_reflect.ast_is_unit base ->
    let bn = match binder with Some b -> b.A.txt | None -> "_" in
    let mentions = ref false in
    Refine_encode.iter_all (function A.EVar v when v.A.txt = bn -> mentions := true | _ -> ()) pred;
    if !mentions then Error (Printf.sprintf "its theorem mentions `%s`, the unit value" bn)
    else Ok (bn, pred)
  | _ -> Error "its result type must be `{Unit | P}`, where `P` is the theorem"

(* A name the body of [fd] binds again that is also one of its parameters
   (soundness review F1): the theorem talks about the parameters' values at
   entry, but each tail is checked under the names in scope there, so a
   `let n = 0` or an inner `Cons(_, xs)` would be read as the parameter. *)
let lemma_rebound_param (fd : A.fn_def) : string option =
  let params =
    List.concat_map
      (fun (c : A.fn_clause) ->
        List.concat_map
          (function A.FPNamed p | A.FPDefault (p, _) -> [ p.A.param_name.A.txt ] | A.FPPat _ -> [])
          c.A.fc_params)
      fd.A.fn_clauses
  in
  let rec pat acc (p : A.pattern) =
    match p with
    | A.PatVar n -> n.A.txt :: acc
    | A.PatAs (q, n, _) -> pat (n.A.txt :: acc) q
    | A.PatCon (_, ps) | A.PatAtom (_, ps, _) | A.PatTuple (ps, _) | A.PatOr (ps, _) -> List.fold_left pat acc ps
    | A.PatRecord (fs, _) -> List.fold_left (fun acc (_, q) -> pat acc q) acc fs
    | A.PatWild _ | A.PatLit _ -> acc
  in
  let bound = ref [] in
  let rec go (e : A.expr) =
    (match e with
     | A.ELet (b, _) -> bound := pat !bound b.A.bind_pat
     | A.EMatch (_, brs, _) -> List.iter (fun (br : A.branch) -> bound := pat !bound br.A.branch_pat) brs
     | A.ELam (ps, _, _) -> List.iter (fun (p : A.param) -> bound := p.A.param_name.A.txt :: !bound) ps
     | A.ELetFn (n, ps, _, _, _) ->
       bound := n.A.txt :: List.map (fun (p : A.param) -> p.A.param_name.A.txt) ps @ !bound
     | A.ELetQ (p, _, _, _) | A.ELetStar (p, _, _, _) -> bound := pat !bound p
     | _ -> ());
    List.iter go (Refine_encode.children e)
  in
  List.iter (fun (c : A.fn_clause) -> go c.A.fc_body) fd.A.fn_clauses;
  List.find_opt (fun p -> List.mem p !bound) params

let warn_unknown_attributes errctx (decls : A.decl list) : unit =
  let check (fd : A.fn_def) =
    List.iter
      (fun a ->
        let name = match String.index_opt a ':' with Some i -> String.sub a 0 i | None -> a in
        (* `hcr_logic` marks the simulation steps Desugar_simulation
           generates; no user writes it, so it is not offered either. *)
        if name <> "hcr_logic" && not (List.mem name known_fn_attributes) then begin
          let near =
            List.filter (fun k -> edit_distance k name <= 2) known_fn_attributes
            |> List.sort (fun x y -> compare (edit_distance x name) (edit_distance y name))
          in
          Err.warning ~code:Err.Code.unknown_attribute errctx ~span:fd.A.fn_name.A.span
            (Printf.sprintf "Unknown attribute `@[%s]` on `%s`: it is ignored.%s" name
               fd.A.fn_name.A.txt
               (match near with
                | k :: _ -> Printf.sprintf "\nnote: did you mean `@[%s]`?" k
                | [] ->
                  Printf.sprintf "\nnote: the function attributes are %s."
                    (String.concat ", " (List.map (Printf.sprintf "`@[%s]`") known_fn_attributes))))
        end)
      fd.A.fn_attrs
  in
  let rec go decls =
    List.iter
      (function
        | A.DFn (fd, _) -> check fd
        | A.DMod (_, _, ds, _) | A.DDescribe (_, ds, _) -> go ds
        | A.DImpl (idf, _) -> List.iter (fun (_, fd) -> check fd) idf.A.impl_methods
        | _ -> ())
      decls
  in
  go decls

(* ── Termination, phase 4: `@[diverges]` conflicts (§2.2) ────────────────
   `@[diverges]` says "not claimed to terminate", so it contradicts an
   attribute that claims or needs termination on the same function:
   `@[decreases]` (a metric to check) and `@[measure]` (a logical function,
   which must terminate to be a consistent axiom, F5).  A measure that
   reaches a `@[diverges]` function through any chain of calls is the same
   contradiction one step removed.  Syntactic over the attributes, plus the
   termination graph when some measure and some `@[diverges]` coexist. *)
let diverges_conflicts errctx (term : Refine_term.t Lazy.t) (decls : A.decl list)
    (measures : (string * A.fn_def) list) : unit =
  let any_diverges = ref false in
  let rec go decls =
    List.iter
      (function
        | A.DFn (fd, _) ->
          if List.mem "diverges" fd.A.fn_attrs then begin
            any_diverges := true;
            let with_ =
              (if List.mem "measure" fd.A.fn_attrs then [ "`@[measure]`" ] else [])
              @ if List.mem_assoc "decreases" fd.A.fn_attr_args then [ "`@[decreases]`" ] else []
            in
            if with_ <> [] then
              Err.error ~code:Err.Code.diverges_conflict errctx ~span:fd.A.fn_name.A.span
                (Printf.sprintf
                   "`%s` is marked `@[diverges]` and %s: `@[diverges]` says the function is not \
                    claimed to terminate, %s.\nnote: remove one of them."
                   fd.A.fn_name.A.txt (String.concat " and " with_)
                   (if List.mem "measure" fd.A.fn_attrs then
                      "and a measure is evaluated in the logic, where it must terminate"
                    else "and a metric claims that it does"))
          end
        | A.DMod (_, _, ds, _) | A.DDescribe (_, ds, _) -> go ds
        (* No [DImpl] case: the parser rejects an attribute on an impl
           method, so no impl method can carry `@[diverges]`. *)
        | _ -> ())
      decls
  in
  go decls;
  if !any_diverges && measures <> [] then begin
    let t = Lazy.force term in
    let g = t.Refine_term.graph in
    List.iter
      (fun (name, (fd : A.fn_def)) ->
        if not (List.mem "diverges" fd.A.fn_attrs) then
          match Refine_term.unit_at g fd.A.fn_name.A.span with
          | None -> ()
          | Some u -> (
            let si = g.Refine_term.scc_of.(u.Refine_term.u_id) in
            let marked =
              List.find_map
                (fun r ->
                  List.find_opt
                    (fun v -> Refine_term.is_diverges g.Refine_term.units.(v))
                    g.Refine_term.sccs.(r))
                (si :: Refine_term.reachable_sccs g si)
            in
            match marked with
            | Some v ->
              Err.error ~code:Err.Code.diverges_conflict errctx ~span:fd.A.fn_name.A.span
                (Printf.sprintf
                   "@[measure] `%s` calls `%s`, which is marked `@[diverges]`: a measure is \
                    evaluated in the logic and must terminate, so it cannot depend on a function \
                    that is not claimed to."
                   name g.Refine_term.units.(v).Refine_term.u_name)
            | None -> ()))
      measures
  end

(* ── Termination, phase 2: the messages ─────────────────────────────────── *)

(* Whether the function declared at a span sits in a `cap verified` decl list
   (the rule [visit_decls] applies: each list decides for itself, a
   `describe` block inherits). *)
let verified_fn_spans (decls : A.decl list) : (A.span, bool) Hashtbl.t =
  let tbl = Hashtbl.create 64 in
  let rec go v decls =
    List.iter
      (function
        | A.DFn (fd, _) -> Hashtbl.replace tbl fd.A.fn_name.A.span v
        | A.DMod (_, _, ds, _) -> go (decls_declare_verified ds) ds
        | A.DDescribe (_, ds, _) -> go v ds
        | _ -> ())
      decls
  in
  go (decls_declare_verified decls) decls;
  tbl

(* Whether the unit declared at a span (a function, an `impl` method, an
   actor handler) sits in a decl list declaring `cap <opt>`, by the same
   rule: each list decides for itself, a `describe` block inherits. *)
let cap_unit_spans (opt : string) (decls : A.decl list) : (A.span, bool) Hashtbl.t =
  let tbl = Hashtbl.create 64 in
  let declares ds = List.exists (function A.DOpts (opts, _) -> List.mem opt opts | _ -> false) ds in
  let rec go v decls =
    List.iter
      (function
        | A.DFn (fd, _) -> Hashtbl.replace tbl fd.A.fn_name.A.span v
        | A.DImpl (idf, _) ->
          List.iter (fun (_, (fd : A.fn_def)) -> Hashtbl.replace tbl fd.A.fn_name.A.span v) idf.A.impl_methods
        | A.DActor (_, _, actor, _) ->
          List.iter
            (fun (h : A.actor_handler) -> Hashtbl.replace tbl h.A.ah_msg.A.span v)
            (A.actor_body_handlers actor)
        | A.DMod (_, _, ds, _) -> go (declares ds) ds
        | A.DDescribe (_, ds, _) -> go v ds
        | _ -> ())
      decls
  in
  go (declares decls) decls;
  tbl

let metric_str (m : A.expr list) : string =
  match m with
  | [ e ] -> pred_str e
  | es -> "(" ^ String.concat ", " (List.map pred_str es) ^ ")"

(* Phase 4 (§6, the LSP row): the exit guard `x == 0` of a metric `x` whose
   counterexample is negative is the classic `down` mistake; `x <= 0` is the
   usual repair.  The guard is searched in the failing caller's own clauses:
   an `if` whose condition is exactly `x == 0` (or `0 == x`).

   The repair is a NOTE, never the diagnostic's machine fix: it changes what
   the program does (a call that hung returns the base case instead), so
   `forge fix` must not apply it unasked.  The LSP offers it as an explicit,
   non-preferred quick fix read from the note (code_actions_diag.ml), the
   convention the `try `@[decreases(e)]`` note follows. *)
let eq_zero_exit (u : Refine_term.unit_) (x : string) : A.span option =
  let found = ref None in
  let is_x = function A.EVar n -> n.A.txt = x | _ -> false in
  let is_zero = function A.ELit (A.LitInt 0, _) -> true | _ -> false in
  List.iter
    (fun (o : Refine_term.owner) ->
      Refine_encode.iter_all
        (fun e ->
          match e with
          | A.EIf ((A.EApp (A.EVar { A.txt = "=="; _ }, [ a; b ], sp) as _c), _, _, _)
            when !found = None && ((is_x a && is_zero b) || (is_zero a && is_x b)) ->
            found := Some sp
          | _ -> ())
        o.Refine_term.o_body)
    u.Refine_term.u_clauses;
  !found

(* The witness names [x] with a negative value ("n = -1", "m = 0, n = -3"). *)
let model_negative (cx : string) (x : string) : bool =
  let pre = x ^ " = -" in
  List.exists
    (fun part ->
      let part = String.trim part in
      String.length part > String.length pre && String.sub part 0 (String.length pre) = pre)
    (String.split_on_char ',' cx)

(* The `termination_unproved` text for SCC [si], whose certificate [cert] is
   `unproved:*`: the span to report at, and the message (with the `x == 0` ->
   `x <= 0` note when it applies). *)
let unproved_text (t : Refine_term.t) (certs : string array) fails (si : int) : A.span * string =
  let g = t.Refine_term.graph in
  let members = g.Refine_term.sccs.(si) in
  let annotated =
    List.filter (fun u -> g.Refine_term.units.(u).Refine_term.u_decreases <> None) members
  in
  let un = g.Refine_term.units.(match annotated with u :: _ -> u | [] -> List.hd members) in
  let name = un.Refine_term.u_name in
  let cert = certs.(si) in
  (* [guard] is the exit to suggest, named after the program's own metric;
     [None] when a more specific note already proposes it (§X4: one cause,
     not the same advice twice). *)
  let note ~guard =
    "\nnote: a metric must stay at least 0 and fall at every recursive call (left to \
     right, for several components). "
    ^ (match guard with
       | Some g ->
         Printf.sprintf "Guard the recursion (%s), refine the parameter (`{Int | _ >= 0}`), \
                         or write a metric that does fall." g
       | None -> "Otherwise refine the parameter (`{Int | _ >= 0}`), or write a metric that does fall.")
    ^
    (* Phase 5 fills [suggest_metric]; the LSP offers the note as an action. *)
    match !Refine_term.suggest_metric t si with
    | Some es -> Printf.sprintf "\nnote: try `@[decreases(%s)]`." (String.concat ", " (List.map pred_str es))
    | None -> ""
  in
  let generic_guard = "an exit taken before the metric would go below 0" in
  match fails.(si) with
  | Some ((site : Refine_term.metric_site), v) ->
    let e = site.Refine_term.ms_edge in
    let callee = g.Refine_term.units.(e.Refine_term.e_dst).Refine_term.u_name in
    let call =
      pred_str
        (A.EApp (A.EVar { A.txt = callee; A.span = e.Refine_term.e_span }, e.Refine_term.e_args,
                 e.Refine_term.e_span))
    in
    let cx =
      match v with
      | Some (Obligation.Skipped (Obligation.Not_decreasing cx)) when cx <> "" -> Some cx
      | _ -> None
    in
    let why =
      match (v, cx) with
      | _, Some cx -> ": e.g. " ^ cx
      | None, _ -> " (the checker did not reach this call)"
      | _ -> ""
    in
    let fix_note =
      match (site.Refine_term.ms_caller_metric, cx) with
      | [ A.EVar x ], Some cx when model_negative cx x.A.txt -> (
        match eq_zero_exit g.Refine_term.units.(e.Refine_term.e_src) x.A.txt with
        | Some _ ->
          Printf.sprintf "\nnote: the exit `%s == 0` misses a negative `%s`; `%s <= 0` covers it."
            x.A.txt x.A.txt x.A.txt
        | None -> "")
      | _ -> ""
    in
    ( e.Refine_term.e_span,
      Printf.sprintf
        "`%s` is not shown to terminate: the recursive call `%s` is not shown to decrease `%s`%s%s%s"
        name call (metric_str site.Refine_term.ms_caller_metric) why fix_note
        (note ~guard:(match site.Refine_term.ms_caller_metric with
             | _ when fix_note <> "" -> None
             | [ A.EVar x ] -> Some (Printf.sprintf "an exit such as `%s <= 0`" x.A.txt)
             | _ -> Some generic_guard)) )
  | None ->
    let r = if String.length cert > 9 then String.sub cert 9 (String.length cert - 9) else cert in
    let why =
      match String.index_opt r ':' with
      | Some i when String.sub r 0 i = "unannotated" ->
        Printf.sprintf
          "`%s`, in the same recursive cycle, has no `@[decreases]` with as many components"
          (String.sub r (i + 1) (String.length r - i - 1))
      | _ -> (
        match r with
        | "reference" ->
          "it is passed as a function value inside its own recursion, so no metric can be checked there"
        | "non-positive" -> "it calls a function value of a type that is not strictly positive"
        | "unresolved" ->
          let names =
            List.sort_uniq compare
              (List.filter_map
                 (fun (u, n) -> if List.mem u members then Some ("`" ^ n ^ "`") else None)
                 g.Refine_term.unresolved)
          in
          Printf.sprintf
            "its recursive cycle calls %s, which the termination checker cannot resolve to a \
             function, an interface method, a builtin or an extern, so it may diverge"
            (String.concat ", " names)
        | "no-int-parameter" -> "a function in its recursive cycle has no Int parameter to measure"
        | "no-structural-arg" ->
          "no argument shrinks structurally at every recursive call, and no Int metric was checked"
        | "shadowed" ->
          "a recursive call sits under a binding that reuses a parameter the metric names, so \
           the metric would read the inner value"
        | "" -> "its recursion was not checked"
        | r -> r)
    in
    (un.Refine_term.u_span,
     Printf.sprintf "`%s` is not shown to terminate: %s%s" name why (note ~guard:(Some generic_guard)))

(* `termination_unproved` (§3.4) for each ANNOTATED SCC the certificate did
   not prove (decision D2: never for an unannotated one): a warning, or an
   error under `cap verified` or `cap total` ([strict]), the one escalation
   phase 2 has (an annotated `@[decreases]` that fails, §6).  Returns the
   SCCs it reported, so the `cap total` pass does not repeat them. *)
let report_termination errctx (t : Refine_term.t) (certs : string array) fails
    ~(strict : A.span -> bool) : int list =
  let g = t.Refine_term.graph in
  let reported = ref [] in
  Array.iteri
    (fun si members ->
      let annotated =
        List.filter (fun u -> g.Refine_term.units.(u).Refine_term.u_decreases <> None) members
      in
      let cert = certs.(si) in
      if annotated <> [] && String.length cert > 9 && String.sub cert 0 9 = "unproved:"
         && cert <> "unproved:invalid-decreases"
      then begin
        reported := si :: !reported;
        let strict = List.exists (fun u -> strict g.Refine_term.units.(u).Refine_term.u_span) annotated in
        let span, text = unproved_text t certs fails si in
        if strict then Err.error ~code:Err.Code.termination_unproved errctx ~span text
        else Err.warning ~code:Err.Code.termination_unproved errctx ~span text
      end
      else if annotated <> [] && cert = "diverges" then
        (* A `@[decreases]` on a member of a cycle that a SIBLING marks
           `@[diverges]` (the same function is a [diverges_conflict]). *)
        List.iter
          (fun u ->
            let un = g.Refine_term.units.(u) in
            if not (Refine_term.is_diverges un) then
              match List.find_opt (fun v -> Refine_term.is_diverges g.Refine_term.units.(v)) members with
              | Some v ->
                Err.warning ~code:Err.Code.attribute_no_effect errctx ~span:un.Refine_term.u_span
                  (Printf.sprintf
                     "`@[decreases]` on `%s` has no effect: its recursive cycle includes `%s`, \
                      which is marked `@[diverges]`, so no metric is checked."
                     un.Refine_term.u_name g.Refine_term.units.(v).Refine_term.u_name)
              | None -> ())
          annotated)
    g.Refine_term.sccs;
  !reported

(* `cap total` (§4.1, D2, phase 4): every unit of a `cap total` decl list
   must be shown to terminate, `main` (and its local functions) exempt
   (§3.7).  A unit marked `@[diverges]` declares that it may not, which
   `cap total` accepts, as Idris's `partial` does under `%default total`;
   a unit that reaches one, or shares a recursive cycle with one, is an
   error until it is marked too (the burden D4 lifts everywhere else).  An
   actor handler must return per message.  [total u] says whether unit [u] is in such a list; [reported]
   are the SCCs [report_termination] already worded. *)
let report_cap_total errctx (t : Refine_term.t) (certs : string array) fails
    (dv : Refine_term.culprit option array) ~(total : Refine_term.unit_ -> bool) ~(reported : int list)
    : unit =
  let module RT = Refine_term in
  let g = t.RT.graph in
  let exempt (u : RT.unit_) =
    let top = g.RT.units.(u.RT.u_top) in
    top.RT.u_name = "main" || RT.is_diverges u || RT.is_diverges top
  in
  let note =
    "\nnote: `cap total` asks every function of this module to terminate (`main` is exempt). \
     Mark a function meant to run for ever `@[diverges]`."
  in
  Array.iteri
    (fun si members ->
      let members = List.filter (fun u -> total g.RT.units.(u) && not (exempt g.RT.units.(u))) members in
      match (members, dv.(si)) with
      | [], _ | _, None -> ()
      | _ :: _, Some c ->
        let cu = RT.culprit_unit c in
        if g.RT.scc_of.(cu) = si then begin
          match c with
          | RT.Marked v ->
            (* A sibling in the cycle is marked, and [members] are the ones
               that are not: under `cap total` each member of such a cycle
               must say so itself (Idris's `partial`).  Outside the cap one
               mark covers its cycle, for the report and the hypothesis. *)
            List.iter
              (fun u ->
                let un = g.RT.units.(u) in
                Err.error ~code:Err.Code.termination_unproved errctx ~span:un.RT.u_span
                  (Printf.sprintf
                     "`%s` may not terminate: it is in a recursive cycle with `%s`, which is \
                      marked `@[diverges]`; under `cap total` every function of that cycle must \
                      be marked too."
                     un.RT.u_name g.RT.units.(v).RT.u_name
                  ^ note))
              members
          | RT.Uncertified _ when List.mem si reported -> ()
          | RT.Uncertified _ ->
            let span, text = unproved_text t certs fails si in
            Err.error ~code:Err.Code.termination_unproved errctx ~span (text ^ note)
          | RT.Unresolved_call _ ->
            let un = g.RT.units.(List.hd members) in
            Err.error ~code:Err.Code.termination_unproved errctx ~span:un.RT.u_span
              (Printf.sprintf "`%s` is not shown to terminate: %s.%s" un.RT.u_name
                 (RT.culprit_text g un.RT.u_id c) note)
        end
        else
          List.iter
            (fun u ->
              let un = g.RT.units.(u) in
              let text =
                if un.RT.u_kind = RT.Handler then
                  Printf.sprintf "handler `%s` may not return: %s." un.RT.u_name (RT.culprit_text g u c)
                else Printf.sprintf "`%s` may not terminate: %s." un.RT.u_name (RT.culprit_text g u c)
              in
              Err.error ~code:Err.Code.termination_unproved errctx ~span:un.RT.u_span (text ^ note))
            members)
    g.RT.sccs

(* A SCRATCH walk that discharges the termination obligations [sites]
   (phases 3 and 5): over [decls] (the caller filters it to the top-level
   functions it needs), into a throwaway error context and scratch ledger,
   with every module-wide cell the walk can move saved and restored, so the
   real walk, or the next scratch walk, starts exactly where it would have.
   No witness runs: termination reads only whether an obligation was
   PROVED, which no witness decides, and a witness run against a diverging
   function burns its whole fuel.  No return is checked
   ([calls_only_walk]).  [after] runs inside the scratch ledger, before it
   is thrown away.  Returns the verdicts recorded at each obligation's call
   span. *)
let term_scratch_walk ~root defs (decls : A.decl list)
    ~(sites : (A.span, Refine_term.metric_site) Hashtbl.t) ~(after : unit -> unit) :
    (A.span, Obligation.verdict list) Hashtbl.t =
  with_proof_scratch @@ fun () ->
  let saved_sites = !term_sites in
  let saved_verdicts = Hashtbl.copy term_verdicts in
  let saved_acc = Hashtbl.copy annotated_acc_facts in
  let saved_ctr = !ret_ctr and saved_budget = !Witness.wall_budget in
  let saved_mal = !March_refine.Solver.malformed_count
  and saved_malm = !March_refine.Solver.malformed_messages in
  let saved_promoted = !promoted_sites and saved_locals = !local_elem_ret_proved in
  let saved_last = !last_elem_return_proved in
  Hashtbl.reset term_verdicts;
  Fun.protect
    ~finally:(fun () ->
      term_sites := saved_sites;
      Hashtbl.reset term_verdicts;
      Hashtbl.iter (Hashtbl.replace term_verdicts) saved_verdicts;
      Hashtbl.reset annotated_acc_facts;
      Hashtbl.iter (Hashtbl.replace annotated_acc_facts) saved_acc;
      ret_ctr := saved_ctr;
      Witness.wall_budget := saved_budget;
      March_refine.Solver.malformed_count := saved_mal;
      March_refine.Solver.malformed_messages := saved_malm;
      promoted_sites := saved_promoted;
      local_elem_ret_proved := saved_locals;
      last_elem_return_proved := saved_last;
      calls_only_walk := false)
    (fun () ->
      Obligation.with_scratch (fun () ->
          term_sites := sites;
          Witness.wall_budget := 0;
          calls_only_walk := true;
          visit_decls ~root (Err.create ()) defs rctx0 decls;
          after ();
          Hashtbl.copy term_verdicts))

(** Reflection demand: the cycles already searched for a metric in this
    module's check (every pass shares it), and the metric each proved one
    was certified with, by member. *)
let reflect_searched : (A.span, unit) Hashtbl.t = Hashtbl.create 16

let reflect_metrics : (A.span, A.expr list) Hashtbl.t = Hashtbl.create 16

(** Set when the search certified a recursive lemma: the module is checked
    once more, and the induction gate then plans the metric found
    ([found_metric]) as it plans a written `@[decreases]`. *)
let reflect_rerun = ref false

(** The metric the search found for every member of SCC [si], if it found
    one: [Refine_term.plan_metrics]' [~override]. *)
let found_metric (g : Refine_term.graph) (si : int) : (int * A.expr list) list option =
  if Hashtbl.length reflect_metrics = 0 then None
  else
    let ms = g.Refine_term.sccs.(si) in
    let per = List.map (fun u -> (u, Hashtbl.find_opt reflect_metrics g.Refine_term.units.(u).Refine_term.u_span)) ms in
    if ms <> [] && List.for_all (fun (_, m) -> m <> None) per then Some (List.map (fun (u, m) -> (u, Option.get m)) per)
    else None

(* ── Termination phase 3: the certificate that licenses the IH (§4.2) ─────
   Called by [gate_unverified_posts_ih] once the IH-free rounds have stalled,
   with the items still pending.  It decides, over the contracts proved so
   far, which recursive SCCs may use the induction hypothesis, fills
   [ih_spans] with their eligible call spans, and returns one group per SCC
   that still has pending members.

   An SCC [S] is ELIGIBLE (decision D1, §3.7, §4.4) when
   - its certificate (phase 1 structural, or phase 2 metric with every
     intra-SCC obligation proved) is [structural] or [metric] — never
     [trusted], never [unproved:*];
   - every recursive SCC reachable from it is certified too ("may diverge"
     is inferred upward; no IH for an SCC whose proof crosses into an
     uncertified one).
   A call span of [S] is eligible (rule (a)) when it is an intra-SCC direct
   or lambda edge that the scratch walk reached, and every precondition
   obligation recorded there was PROVED (a callee with a refined parameter
   must have one).

   Demand (§9): the SCCs of the pending items, of every unit declaring an
   element (container) return, and every recursive SCC reachable from them.
   Nothing is planned, and nothing walked, when no recursive SCC is in
   demand: a module with no pending recursive contract pays one graph scan.

   The scratch walk covers only the top-level functions that hold a member
   of a demanded SCC, into a throwaway error context and scratch ledger,
   with every module-wide cell it can move saved and restored, so the real
   walk afterwards starts exactly where it would have.  Its termination
   obligations are discharged with the contracts proved so far: a callee's
   proved post is a true partial-correctness fact (F11), and a callee whose
   post was proved only by its own IH was itself certified, by this same
   rule, earlier in the DAG of SCCs. *)
let ih_prepare ~root ?type_map (term : Refine_term.t Lazy.t) defs (decls : A.decl list)
    (pending : gate_item list) : ih_group list =
  let t = Lazy.force term in
  let g = t.Refine_term.graph in
  let module RT = Refine_term in
  let scc_of u = g.RT.scc_of.(u.RT.u_id) in
  let recursive si = match g.RT.sccs.(si) with u :: _ -> RT.is_recursive g u | [] -> false in
  let d0 = Hashtbl.create 8 in
  List.iter
    (fun (_, _, (fd : A.fn_def), _) ->
      match RT.unit_at g fd.A.fn_name.A.span with
      | Some u when recursive (scc_of u) -> Hashtbl.replace d0 (scc_of u) ()
      | _ -> ())
    pending;
  Array.iter
    (fun (u : RT.unit_) ->
      if u.RT.u_kind <> RT.Handler && ret_elems_of_ty u.RT.u_ret <> None
         && (not (List.mem "assume" u.RT.u_attrs)) && recursive (scc_of u)
      then Hashtbl.replace d0 (scc_of u) ())
    g.RT.units;
  if Hashtbl.length d0 = 0 then []
  else begin
    let d0l = List.sort compare (Hashtbl.fold (fun s () acc -> s :: acc) d0 []) in
    let reach = List.map (fun s -> (s, RT.reachable_sccs g s)) d0l in
    let demand = Hashtbl.copy d0 in
    List.iter (fun (_, rs) -> List.iter (fun r -> if recursive r then Hashtbl.replace demand r ()) rs) reach;
    let pl =
      RT.plan_metrics ?type_map ~is_measure ~override:(found_metric g)
        ~demanded:(fun u -> Hashtbl.mem demand (scc_of u))
        t
    in
    (* The top-level functions to walk: the holders of a member of an IH SCC
       (rule (a) needs its preconditions) or of a pending metric SCC. *)
    let walk_tops = Hashtbl.create 8 in
    Hashtbl.iter
      (fun si () ->
        if Hashtbl.mem d0 si || pl.RT.pl_status.(si) = RT.St_pending then
          List.iter
            (fun u -> Hashtbl.replace walk_tops g.RT.units.(g.RT.units.(u).RT.u_top).RT.u_span ())
            g.RT.sccs.(si))
      demand;
    let watched =
      List.concat_map
        (fun si ->
          List.concat_map
            (fun u -> List.filter (fun e -> e.RT.e_kind <> RT.Reference) (RT.intra g u))
            g.RT.sccs.(si))
        d0l
    in
    let rec filter (ds : A.decl list) : A.decl list =
      List.filter_map
        (function
          | A.DFn (fd, _) as d when Hashtbl.mem walk_tops fd.A.fn_name.A.span -> Some d
          | A.DMod (n, v, ds, sp) -> Some (A.DMod (n, v, filter ds, sp))
          | (A.DAlias _ | A.DUse _) as d -> Some d
          | _ -> None)
        ds
    in
    let pre_ok = Hashtbl.create 16 in
    Hashtbl.reset ih_watch;
    Hashtbl.reset ih_reached;
    List.iter (fun e -> Hashtbl.replace ih_watch e.RT.e_span ()) watched;
    let verdicts =
      Fun.protect
        ~finally:(fun () -> Hashtbl.reset ih_watch)
        (fun () ->
          term_scratch_walk ~root defs (filter decls) ~sites:pl.RT.pl_sites ~after:(fun () ->
              (* Rule (a)'s precondition half, read before the scratch
                 ledger is thrown away. *)
              List.iter
                (fun (e : RT.edge) ->
                  let obs =
                    List.filter
                      (fun (o : Obligation.t) -> o.Obligation.kind = Obligation.Precondition)
                      (Obligation.obligations_at e.RT.e_span)
                  in
                  let callee_refined =
                    List.exists
                      (function Some ty -> ty_has_refinement ty | None -> false)
                      g.RT.units.(e.RT.e_dst).RT.u_param_tys
                  in
                  if Hashtbl.mem ih_reached e.RT.e_span
                     && List.for_all (fun (o : Obligation.t) -> o.Obligation.verdict = Obligation.Proved) obs
                     && ((not callee_refined) || obs <> [])
                  then Hashtbl.replace pre_ok e.RT.e_span ())
                watched))
    in
    let certs, _ =
      RT.finish t pl ~verdicts:(fun sp -> Option.value ~default:[] (Hashtbl.find_opt verdicts sp))
    in
    let certified si = certs.(si) = "structural" || certs.(si) = "metric" in
    (* "May diverge" is inferred upward: an uncertified recursive SCC, or any
       SCC (recursive or not) calling a name the graph could not resolve
       ([Refine_term.calls_unresolved]: review fixes, fail closed). *)
    (* A cycle of stdlib lemmas the manifest vouches for was certified when
       the manifest was written, with the files it reaches as they are now
       (that is what its digest covers).  This run does not walk such a
       lemma, so it has no certificate for it here; without this rule a
       recursive lemma of one stdlib file could not use its induction
       hypothesis once it called a recursive lemma of another (`Map`'s laws
       over `Hamt`'s, 2026-12-31). *)
    let vouched r =
      match g.RT.sccs.(r) with
      | [] -> false
      | us ->
        List.for_all
          (fun u ->
            let un = g.RT.units.(u) in
            List.mem "lemma" un.RT.u_attrs && Hashtbl.mem lemma_manifest_ok un.RT.u_span)
          us
    in
    let may_diverge r =
      (recursive r && not (certified r) && not (vouched r)) || RT.calls_unresolved g r || RT.scc_diverges g r
    in
    (* MARCH_REFLECT_DEBUG=ih: why a recursive lemma or function may not use
       its induction hypothesis. *)
    if Sys.getenv_opt "MARCH_REFLECT_DEBUG" = Some "ih" then
      List.iter
        (fun (si, rs) ->
          let name r = match g.RT.sccs.(r) with u :: _ -> g.RT.units.(u).RT.u_name | [] -> "?" in
          let why =
            (if certified si then [] else [ "its own recursion has no certificate (" ^ certs.(si) ^ ")" ])
            @ (if RT.calls_unresolved g si then [ "it calls a name that does not resolve" ] else [])
            @ List.filter_map
                (fun r ->
                  if not (may_diverge r) then None
                  else
                    Some
                      (Printf.sprintf "it reaches `%s`, which %s" (name r)
                         (if RT.calls_unresolved g r then "calls a name that does not resolve"
                          else if RT.scc_diverges g r then "is marked as diverging"
                          else "has no termination certificate (" ^ certs.(r) ^ ")")))
                rs
          in
          Printf.eprintf "reflect-ih: %s: %s\n%!" (name si) (if why = [] then "eligible" else String.concat "; " why))
        reach;
    List.filter_map
      (fun (si, rs) ->
        if certified si && (not (RT.calls_unresolved g si)) && not (List.exists may_diverge rs) then begin
          let at = Hashtbl.create 8 in
          List.iter
            (fun (e : RT.edge) ->
              if g.RT.scc_of.(e.RT.e_src) = si && Hashtbl.mem pre_ok e.RT.e_span then begin
                Hashtbl.replace ih_spans e.RT.e_span
                  (e.RT.e_src = e.RT.e_dst, g.RT.units.(e.RT.e_dst).RT.u_span);
                Hashtbl.replace at e.RT.e_span g.RT.units.(e.RT.e_dst).RT.u_span
              end)
            watched;
          let items =
            List.filter
              (fun (_, _, (fd : A.fn_def), _) ->
                match RT.unit_at g fd.A.fn_name.A.span with
                | Some u -> scc_of u = si
                | None -> false)
              pending
          in
          if items = [] then None else Some { ig_items = items; ig_at = at }
        end
        else None)
      reach
  end

(* ── Termination phase 5: metric inference (§3.5) ─────────────────────────
   For each target SCC (one the plan left uncertified for a reason a metric
   could fix), the candidates of [Refine_term.candidates], at most
   [Refine_term.max_candidates] of them, are checked in rounds: round [k]
   plans the [k]-th candidate of every target still open, through
   [Refine_term.plan_metrics ~override] (so each is obliged exactly as a
   written `@[decreases]` would be, one obligation per intra-SCC edge),
   discharges the obligations in one scratch walk of the top-level functions
   holding those SCCs, and decides each SCC by [Refine_term.finish].  A
   candidate is accepted only when its certificate is [metric]: every
   obligation reached and PROVED.  Nothing is trusted, and nothing feeds the
   induction hypothesis or any verdict: the result is a proposal. *)
let inferable_cert (c : string) : bool =
  let pre = "unproved:" in
  let n = String.length pre in
  String.length c > n
  && String.sub c 0 n = pre
  && not
       (List.mem (String.sub c n (String.length c - n))
          [ "reference"; "non-positive"; "unresolved"; "invalid-decreases" ])

(* [decls] cut down to the top-level functions named (by span) in [tops],
   with the modules, aliases and `use`s their names are resolved through. *)
let rec only_tops tops (ds : A.decl list) : A.decl list =
  List.filter_map
    (function
      | A.DFn (fd, _) as d when Hashtbl.mem tops fd.A.fn_name.A.span -> Some d
      | A.DMod (n, v, ds, sp) -> Some (A.DMod (n, v, only_tops tops ds, sp))
      | (A.DAlias _ | A.DUse _) as d -> Some d
      | _ -> None)
    ds

let infer_metrics ~root ?type_map (t : Refine_term.t) defs (decls : A.decl list) ~(targets : int list)
    ~(tried : int -> A.expr list option) : (int * (Refine_term.candidate option * int * int)) list =
  let module RT = Refine_term in
  let g = t.RT.graph in
  let cands = List.map (fun si -> (si, RT.candidates ?type_map ~is_measure ~tried t si)) targets in
  let found = Hashtbl.create 8 and checked = Hashtbl.create 8 in
  for k = 0 to RT.max_candidates - 1 do
    let round =
      List.filter_map
        (fun (si, (cs, _)) ->
          if Hashtbl.mem found si then None else Option.map (fun c -> (si, c)) (List.nth_opt cs k))
        cands
    in
    if round <> [] then begin
      let pl =
        RT.plan_metrics ?type_map ~override:(fun si -> List.assoc_opt si round) ~is_measure
          ~demanded:(fun _ -> false) t
      in
      let in_round si = List.mem_assoc si round in
      let sites = Hashtbl.create 16 in
      Hashtbl.iter
        (fun sp (site : RT.metric_site) ->
          if in_round g.RT.scc_of.(site.RT.ms_edge.RT.e_src) then Hashtbl.replace sites sp site)
        pl.RT.pl_sites;
      let tops = Hashtbl.create 8 in
      List.iter
        (fun (si, _) ->
          if pl.RT.pl_status.(si) = RT.St_pending then
            List.iter
              (fun u -> Hashtbl.replace tops g.RT.units.(g.RT.units.(u).RT.u_top).RT.u_span ())
              g.RT.sccs.(si))
        round;
      let verdicts =
        if Hashtbl.length tops = 0 then Hashtbl.create 1
        else term_scratch_walk ~root defs (only_tops tops decls) ~sites ~after:ignore
      in
      let certs, _ =
        RT.finish t pl ~verdicts:(fun sp -> Option.value ~default:[] (Hashtbl.find_opt verdicts sp))
      in
      List.iter
        (fun (si, c) ->
          Hashtbl.replace checked si (k + 1);
          if certs.(si) = "metric" then Hashtbl.replace found si c)
        round
    end
  done;
  List.map
    (fun (si, (_, total)) ->
      (si, (Hashtbl.find_opt found si, Option.value ~default:0 (Hashtbl.find_opt checked si), total)))
    cands

(* Record [infer_metrics]' results in [Refine_term.last_inferred], by each
   member's declaring span. *)
let record_inferred (t : Refine_term.t) res =
  let module RT = Refine_term in
  let g = t.RT.graph in
  List.iter
    (fun (si, (c, checked, total)) ->
      List.iter
        (fun u ->
          let un = g.RT.units.(u) in
          let m = Option.bind c (List.assoc_opt u) in
          Hashtbl.replace RT.last_inferred un.RT.u_span
            { RT.inf_metric = Option.map (List.map pred_str) m; inf_checked = checked; inf_total = total };
          match m with
          | Some es -> Hashtbl.replace RT.last_inferred_exprs un.RT.u_span es
          | None -> ())
        g.RT.sccs.(si))
    res

(* The functions no certificate can put in the logic: `@[opaque]` ones and
   lemmas ([check_module]'s late certificates skip them). *)
let rec nonreflecting_spans acc (ds : A.decl list) =
  List.fold_left
    (fun acc -> function
      | A.DFn (fd, _) when List.mem "opaque" fd.A.fn_attrs || is_lemma fd -> fd.A.fn_name.A.span :: acc
      | A.DMod (_, _, inner, _) -> nonreflecting_spans acc inner
      | _ -> acc)
    acc ds

(* ── Metric certificates before the encoder ─────────────────────────────
   A written `@[decreases]` metric is usually plain arithmetic over the
   guards around the recursive call (`f(n - 1)` under `n > 0`).  Deciding
   those before [Refine_reflect.install] lets the first pass reflect the
   function, where it otherwise takes a second pass over the whole program
   ([check_module]'s late certificates).

   Why such a certificate is sound: a certificate must not rest on the
   function's own equation, directly or through a fact that was proved with
   it.  Here there is no equation at all (reflection is off: the encoder is
   not built yet), and no fact another proof supplies: every callee's return
   contract is removed from [defs], no lemma, induction hypothesis, element
   return, constructor or handler contract is registered, and no measure has
   axioms.  What is left is the path to the call, the caller's own parameter
   refinements and the asserts proved on the way: a subset of what the late
   route's first pass has, so nothing is certified here that it would not
   certify.

   A cycle not proved here takes the late route, as before.  The tables
   emptied below are the ones a walk reads and the pass has not filled yet;
   they still hold the previous module's rows, and each one is reset and
   filled again further down the pass. *)
type early_state =
  | Early_untried
  | Early_done of int  (** the pass has run it; how many functions it certified *)
  | Early_off  (** given up for this module: see [Early_certs_abandoned] *)

let early_state = ref Early_untried

(* Cycles certified early since the process started (read by tests). *)
let early_certified = ref 0

(* The functions the current module's early pass certified. *)
let early_spans : A.span list ref = ref []

(* The metric search after the walk found a metric in a pass that had early
   certificates.  The late route searches with fewer functions reflected, so
   it could fail there, or settle on another candidate, and it does not search
   a cycle twice.  So that the answer cannot depend on the route,
   [check_module] starts again without early certificates.  A search that
   finds nothing needs no restart: the late route's has a subset of its
   facts, so it finds nothing either.

   Nor does a search that no early certificate can reach.  A searched cycle
   is one a predicate or a proof of the program reaches, and its scratch walk
   reads that cycle, what it calls and what their signatures call.  When no
   early-certified function is in that set, the walk has the same equations
   on both routes, so it finds the same metric.  The stdlib's own written
   metrics are the case that matters: they come with every program, and a
   program that reasons about none of them must not pay a pass for them. *)
exception Early_certs_abandoned

(* [MARCH_REFINE_EARLY_CERTS=0] turns it off (an A/B switch for the tests and
   the oracle, not a user setting). *)
let early_certs_on () =
  Sys.getenv_opt "MARCH_REFINE_EARLY_CERTS" <> Some "0" && Sys.getenv_opt "MARCH_REFLECT" <> Some "0"

(* Run [f] with a solver process, solver health and a proof ledger of its
   own, so the pass that follows starts exactly where it would have. *)
let with_private_solver (f : unit -> 'a) : 'a =
  let module RS = Reflect_state in
  let module Solver = March_refine.Solver in
  let save cell = let value = !cell in fun () -> cell := value in
  let restore = Reflect_stage.snapshot () in
  let restore_state =
    [ save RS.frontier_seen; save RS.links; save scope_fact_dropped;
      save Refine.shared_solver; save Refine.solver_failure; save Refine.queried;
      save Refine.consecutive_hangs; save Refine.queries_asked; save Refine.queries_unanswered;
      save Refine.last_core; save Refine.last_assumed;
      save Solver.malformed_count; save Solver.malformed_messages ]
  in
  let uses = Hashtbl.copy Obligation.uses_tbl in
  Refine.shared_solver := None;
  Fun.protect ~finally:(fun () ->
    Refine.shutdown ();
    List.iter (fun f -> f ()) restore_state;
    restore ();
    Hashtbl.reset Obligation.uses_tbl;
    Hashtbl.iter (Hashtbl.replace Obligation.uses_tbl) uses) f

let early_metric_certs ~root ?type_map (t : Refine_term.t) (decls : A.decl list) : A.span list =
  let module RT = Refine_term in
  let g = t.RT.graph in
  let skip = Hashtbl.create 64 in
  List.iter (fun sp -> Hashtbl.replace skip sp ()) (nonreflecting_spans [] decls);
  let span_of u = g.RT.units.(u).RT.u_span in
  let wanted si = List.exists (fun u -> not (Hashtbl.mem skip (span_of u))) g.RT.sccs.(si) in
  let pl = RT.plan_metrics ?type_map ~is_measure ~demanded:(fun _ -> false) t in
  let pending =
    List.filter
      (fun si -> pl.RT.pl_status.(si) = RT.St_pending && wanted si)
      (List.init (Array.length g.RT.sccs) Fun.id)
  in
  if pending = [] then []
  else begin
    let picked = Hashtbl.create 16 and tops = Hashtbl.create 16 and sites = Hashtbl.create 16 in
    List.iter
      (fun si ->
        Hashtbl.replace picked si ();
        List.iter (fun u -> Hashtbl.replace tops (span_of g.RT.units.(u).RT.u_top) ()) g.RT.sccs.(si))
      pending;
    Hashtbl.iter
      (fun sp (site : RT.metric_site) ->
        if Hashtbl.mem picked g.RT.scc_of.(site.RT.ms_edge.RT.e_src) then Hashtbl.replace sites sp site)
      pl.RT.pl_sites;
    List.iter (fun tbl -> Hashtbl.reset tbl) [ lemma_valid; lemma_unadmitted; lemma_fact_spans; lemma_manifest_ok ];
    Hashtbl.reset lemma_call_sites;
    Hashtbl.reset proof_results;
    Hashtbl.reset proof_assertions;
    Hashtbl.reset ih_spans;
    Hashtbl.reset Refine_reflect.proof_blocks;
    Hashtbl.reset Refine_post.abstractions;
    handler_sigs := Hashtbl.create 1;
    ctor_sigs := { by_ctor = Hashtbl.create 1; by_fields = Hashtbl.create 1 };
    impl_sigs := Hashtbl.create 1;
    reset_param_tables ();
    collect_param_tables decls;
    compute_safety ();
    let defs = collect_all_defs decls in
    Hashtbl.filter_map_inplace
      (fun _ sg -> Some (Option.map (fun sg -> { sg with ret = None; ret_sort = None; ret_ty = None }) sg))
      defs;
    let verdicts =
      with_private_solver (fun () -> term_scratch_walk ~root defs (only_tops tops decls) ~sites ~after:ignore)
    in
    let certs, _ = RT.finish t pl ~verdicts:(fun sp -> Option.value ~default:[] (Hashtbl.find_opt verdicts sp)) in
    List.concat_map
      (fun si ->
        if certs.(si) = "metric" then
          List.filter (fun sp -> not (Hashtbl.mem skip sp)) (List.map span_of g.RT.sccs.(si))
        else [])
      pending
  end

let rec has_decreases (decls : A.decl list) : bool =
  List.exists
    (function
      | A.DFn (fd, _) -> List.mem_assoc "decreases" fd.A.fn_attr_args
      | A.DMod (_, _, ds, _) | A.DDescribe (_, ds, _) -> has_decreases ds
      | _ -> false)
    decls

(* What one pass of [check_module] leaves for a second pass over the same
   module (a late metric certificate re-runs the whole check, see
   [nonreflecting_spans]): results that are functions of the module and its type map
   alone, which no pass changes.
   - [pm_module]: the module as the pass prepared it (markers expanded,
     migration inputs strengthened, anonymous records lifted).  The same
     value, not an equal copy: [pm_term] holds its nodes, and
     [Witness.set_module] knows a module by identity.
   - [pm_term]: the termination graph ([Refine_term.analyze]), a quarter of
     a pass on a large application.
   Keyed on the module the caller passed ([pm_in], by identity) and scoped to
   one [check_module] call, whose type map and deployed baseline
   ([Hcr_baseline]) do not change between its passes. *)
type pass_memo = { pm_in : A.module_; pm_module : A.module_; pm_term : Refine_term.t Lazy.t }

(* [MARCH_REFINE_PASS_MEMO=0] makes every pass compute its own (an A/B switch
   for the tests and the oracle, not a user setting). *)
let pass_memo_on () = Sys.getenv_opt "MARCH_REFINE_PASS_MEMO" <> Some "0"

(* Passes run and termination graphs built since the process started (tests
   observe that a second pass builds none). *)
let passes_run = ref 0
let term_builds = ref 0

(* [check_module_pass]'s early return under [check_module]'s whole-pass skip
   ([nothing_to_check]); [check_module] catches it. *)
exception Nothing_to_check

let check_module_pass ?(root = Sys.getcwd ()) ?(measure_axioms = true)
    ?(stdlib_files : string list = [])
    ?(audit : ((Refine_audit.site * Refine_audit.disposition) list -> unit) option)
    ?(pre_desugar_decls : A.decl list option)
    ?(type_map : (A.span, March_typecheck.Typecheck.ty) Hashtbl.t option)
    ?reflect_certs
    ?(skip_stdlib_bodies : (string -> bool) option) ?(nothing_to_check = false)
    ?(memo : pass_memo option ref = ref None)
    (errctx : Err.ctx) (m : A.module_) : unit =
  let m_in = m in
  (* A second pass over the same module ([check_module]) reads what the
     first one computed from the module alone: see [pass_memo]. *)
  incr passes_run;
  March_refine.Prof.start (Printf.sprintf "pass%d " !passes_run);
  let again = match !memo with Some pm when pm.pm_in == m_in && pass_memo_on () -> Some pm | _ -> None in
  (* The occurrence sugar `T(k[p], v[p])` of an arity-n abstract refinement is
     its long form before anything reads a signature (multi-arg design
     2026-10-18 §9 phase 3).  The identity on a module with no definer of
     several arguments. *)
  let m =
    let ds = Refine_abstract.expand_markers (Refine_abstract.erase_capture_sets m.A.mod_decls) in
    if List.for_all2 ( == ) ds m.A.mod_decls then m else { m with A.mod_decls = ds }
  in
  let pre_desugar_decls =
    Option.map (fun ds -> Refine_abstract.expand_markers (Refine_abstract.erase_capture_sets ds)) pre_desugar_decls
  in
  (* An anonymous-record parameter's field refinements become a refinement
     on the parameter over a synthetic record sort (gap G5). *)
  (* The deployed build's contracts are facts about a migration's input
     (H1/H2): strengthen the old-record parameter before G5 lifts it. *)
  let m = Hcr_baseline.strengthen m in
  let m = Refine_anon.lift m in
  (* What the coverage audit reads: it matches a refinement with its source by
     the predicate's text, which the next step changes. *)
  let audit_decls = m.A.mod_decls in
  (* A lemma that takes a function: each call of it, as an application the
     logic can read ([Fn_value]). *)
  let m =
    match again with
    | Some pm -> pm.pm_module
    | None ->
      Fn_value.reset ();
      let is_fn_at (sp : A.span) =
        match Option.bind type_map (fun tm -> Hashtbl.find_opt tm sp) with
        | Some t -> (match March_typecheck.Typecheck.repr t with March_typecheck.Typecheck.TArrow _ -> true | _ -> false)
        | None -> false
      in
      { m with A.mod_decls = Fn_value.rewrite ~is_fn_at ~binders:fn_binders ~span_of:March_typecheck.Typecheck.span_of_expr m.A.mod_decls }
  in
  March_refine.Prof.mark "prepare module";
  call_type_map := type_map;
  Hashtbl.reset ghost_fn_names;
  let rec note_ghost (ds : A.decl list) =
    List.iter
      (function
        | A.DFn (fd, _) when March_desugar.Ghost.is_ghost_fn fd -> Hashtbl.replace ghost_fn_names fd.A.fn_name.A.txt ()
        | A.DMod (_, _, inner, _) -> note_ghost inner
        | _ -> ())
      ds
  in
  note_ghost m.A.mod_decls;
  (* A module owns one solver declaration scope.  Z3 4.8.x does not reliably
     retract datatype declarations on [pop], even with [:global-decls false]:
     checking a later module that reuses a qualified type name with a different
     shape then yields declaration errors and silently downgrades its VCs to
     [Unknown].  Start each module with a fresh process while retaining solver
     reuse for every VC within the module; the content-addressed VC cache still
     preserves cross-module results. *)
  March_refine.Refine.shutdown ();
  (* Register the module with the witness validator so a Refuted model can be
     confirmed by execution before it is reported (its interpreter env is
     built lazily, on the first candidate that needs it). *)
  (match again with
   | Some _ when m != m_in ->
     (* Before the module was kept, this pass prepared a copy of its own,
        which [Witness.set_module] took for a new module. *)
     Witness.set_module m;
     Witness.restart ()
   | _ -> Witness.set_module m);
  (match again with Some _ -> Lemma_reduce.restart () | None -> Lemma_reduce.reset m);
  (* The ledger is per-module: without this, counts accumulate across every
     compilation in one process (the test binary today, an LSP session
     tomorrow) and a report would describe every module ever checked. *)
  Obligation.reset ();
  Proof_trust.reset ();
  (* Hygiene: [visit_decls] sets this per decl list, but a prior module must
     never be able to leave it on. *)
  strict_verified := false;
  (* Same hygiene, same reason: [Precond_infer.attach_promoted_fixes] drains
     this after the walk, and a site left over from a previous module would
     send it looking for a diagnostic this context never had. *)
  promoted_sites := [];
  (* Same hygiene: a prior module's enclosing function must never leak into
     this module's promotion checks. *)
  enclosing_fn := None;
  Hashtbl.reset abstracts_tbl;
  Hashtbl.reset annotated_acc_facts;
  stdlib_source_files := stdlib_files;
  let mod_name = m.A.mod_name.A.txt in
  March_ast.Entry_module.name := mod_name;
  (* Each gate answers "is the alias still safe?"; a `false` is a WITHDRAWAL,
     and the withdrawal is what a `cap verified` diagnostic must be able to
     name.  The boolean stored is exactly the gate's own answer — this records
     alongside it, it does not decide anything. *)
  withdrawals := [];
  let gate spelling measure ~str (ok, cause) =
    if not ok then
      withdrawals :=
        { wd_spelling = spelling; wd_measure = measure; wd_str = str; wd_span = cause }
        :: !withdrawals;
    ok
  in
  list_length_is_stdlib :=
    gate "List.length" "len" ~str:false (list_length_defs_ok ~mod_name m.A.mod_decls);
  string_byte_size_is_stdlib :=
    gate "String.byte_size" "len" ~str:true
      (string_byte_size_defs_ok ~mod_name m.A.mod_decls);
  array_length_is_stdlib :=
    gate "Array.length" "pvec_length" ~str:false
      (stdlib_member_defs_ok ~md:"Array" ~fn:"length" ~mod_name m.A.mod_decls);
  string_byte_length_is_builtin :=
    gate "string_byte_length" "len" ~str:true
      (bare_builtin_undefined ~mod_name "string_byte_length" m.A.mod_decls);
  March_refine.Prof.mark "reset, stdlib-shape gates";
  let all_mfns = collect_measure_fns m.A.mod_decls in
  adt_ctors_reset ();
  Hashtbl.reset adt_arity;
  Hashtbl.reset ctor_field_sorts_poly;
  Hashtbl.reset ctor_field_sorts;
  Hashtbl.reset ctor_field_names;
  Hashtbl.reset actor_state_adts;
  Hashtbl.reset ctor_param_fields;
  Hashtbl.reset ctor_field_params;
  Hashtbl.reset ctor_field_joint;
  Hashtbl.reset ctor_hidden_params;
  Hashtbl.reset ctor_decls;
  Hashtbl.reset ctor_source;
  Hashtbl.reset opaque_containers;
  Hashtbl.reset axiom_measures;
  Hashtbl.reset measure_base_cases;
  Hashtbl.reset measure_scalar_field_dep;
  Hashtbl.reset measure_preamble_sorts;
  Hashtbl.reset adt_decl_paths;
  Hashtbl.reset adt_canonical;
  measure_preamble := "";
  global_instance_names := [];
  Hashtbl.reset measure_axioms_by_symbol;
  type_preamble := "";
  (* Reset per-module so the SMT constant names a VC is built from are a
     function of the module alone.  Without this the counter drifts across
     repeated [check_module] calls in one process (the test binary today; an
     LSP/REPL embedding tomorrow) and every VC mentioning a propagated
     postcondition misses the content-addressed VC cache forever. *)
  ret_ctr := 0;
  (* Registering the module's (and the built-in) ADTs is NOT part of the
     measure-axiom machinery [measure_axioms] gates: constructor-tag
     refinements build their own small datatype preamble per VC and pay no
     quantifier cost.  Leaving these inside the guard emptied [adt_ctors] under
     `--no-measure-axioms`, which made `is_Some` look like unknown vocabulary
     and produced a warning that is simply false. *)
  register_builtin_adts ();
  register_adt_names m.A.mod_decls;
  finalize_adt_canonical ();
  register_field_sorts m.A.mod_decls;
  (* Zero-argument constant functions a predicate may name (`_ < size_x()`).
     Independent of [measure_axioms]: a constant folds to a literal, no axiom
     is involved. *)
  register_const_fns ~mod_name m.A.mod_decls;
  (* Shape gate FIRST, and its survivors are the ONLY measures registered: a
     `@[measure]` the preamble could never axiomatise nor reflect must not
     enter the predicate vocabulary, or the vocabulary warning goes quiet
     while every call site quietly files an unreflectable-predicate hint.
     Runs regardless of [measure_axioms] — it is about what a measure IS, not
     whether its recursion equations are asserted — and needs [adt_ctors]
     populated, hence its position after [register_adt_names]. *)
  (* Reflection §5 (D2, option A): `@[measure]` asserts that the function is
     reflected.  One that fits today's measure fragment (one parameter, an
     Int or Set result) keeps its quantified axioms: the AXIOM TIER, exactly
     as before.  Any other — several parameters (F2's shape error, lifted), a
     Bool result (F5), a datatype result (F6) — is reflected like every other
     function: the UNFOLDING TIER, never registered as a measure; it must
     pass R1-R9 (checked after [Refine_reflect.install]). *)
  let unfold_measures = ref [] in
  let axiom_tier_ret (fd : A.fn_def) =
    let rec strip (t : A.ty) = match t with A.TyRefine (b, _, _) | A.TyLinear (_, b) -> strip b | t -> t in
    match fd.A.fn_ret_ty with
    | None -> true
    | Some t -> (
      match strip t with
      | A.TyCon ({ A.txt = "Int" | "Set"; _ }, _) -> true
      | _ -> false)
  in
  let several_params (fd : A.fn_def) =
    match fd.A.fn_clauses with c :: _ -> List.length c.A.fc_params >= 2 | [] -> false
  in
  let mfns =
    List.filter
      (fun (name, fd) ->
        match measure_shape_error fd with
        | None when axiom_tier_ret fd -> true
        | None -> unfold_measures := (name, fd) :: !unfold_measures; false
        | Some _ when several_params fd -> unfold_measures := (name, fd) :: !unfold_measures; false
        | Some msg ->
          Err.error ~code:Err.Code.invalid_measure errctx ~span:fd.A.fn_name.A.span
            (Printf.sprintf "@[measure] `%s` %s" name msg);
          false)
      all_mfns
  in
  registered_measures := List.map fst mfns;
  (* Set-valued measures (design §4.4): remember each one's element sort,
     axioms or not (see [set_measure_elem]). *)
  Hashtbl.reset set_measure_elem;
  List.iter
    (fun (name, fd) ->
      match set_ret_elem fd with
      | Some e -> Hashtbl.replace set_measure_elem name e
      | None -> ())
    mfns;
  (* P3: which of the argument ADT's own type parameters a generic set
     measure's element names (`Tree(a)`'s `a`, param 0) — see
     [set_measure_elem_param]. *)
  Hashtbl.reset set_measure_elem_param;
  List.iter
    (fun (name, fd) ->
      match set_ret_elem_param fd with
      | Some i -> Hashtbl.replace set_measure_elem_param name i
      | None -> ())
    mfns;
  (* A set-valued measure is LOGIC: it has no runtime meaning, so a call in
     expression position anywhere in the module is an error, not a value. *)
  (* Every container of expression-position code is walked — plain `fn`
     bodies, `impl` methods, interface default bodies, actor init/handlers,
     top-level `let`s, `app` bodies, `describe`/`test`/`setup` blocks — the
     same set [warn_predicate_decls] walks.  Walking only `fn` bodies let a
     call from an `impl` method pass `--check` and then fail to link
     (`_singleton`, `_union` undefined) under `--compile`. *)
  let rec reject_set_measure_calls (decls : A.decl list) : unit =
    let expr (e : A.expr) =
      iter_all
        (fun e ->
          match e with
          | A.EApp (A.EVar { A.txt; A.span }, _, _) when is_set_measure txt ->
            Err.error ~code:Err.Code.set_measure_call errctx ~span
              (Printf.sprintf
                 "`%s` is a set-valued @[measure]: it is meaningful only inside a \
                  refinement predicate and cannot be called here."
                 txt)
          | _ -> ())
        e
    in
    let fn (fd : A.fn_def) =
      if not (List.mem "measure" fd.A.fn_attrs) then
        List.iter
          (fun (c : A.fn_clause) ->
            List.iter (function A.FPDefault (_, d) -> expr d | _ -> ()) c.A.fc_params;
            Option.iter expr c.A.fc_guard;
            expr c.A.fc_body)
          fd.A.fn_clauses
    in
    List.iter
      (function
        | A.DFn (fd, _) -> fn fd
        | A.DMod (_, _, ds, _) | A.DDescribe (_, ds, _) -> reject_set_measure_calls ds
        | A.DImpl (idf, _) -> List.iter (fun (_, fd) -> fn fd) idf.A.impl_methods
        | A.DInterface (idf, _) ->
          List.iter (fun (m : A.method_decl) -> Option.iter expr m.A.md_default) idf.A.iface_methods
        | A.DLet (_, b, _) -> expr b.A.bind_expr
        | A.DActor (_, _, ad, _) ->
          expr ad.A.actor_init;
          List.iter (fun (h : A.actor_handler) -> expr h.A.ah_body) (A.actor_body_handlers ad)
        | A.DApp (app, _) ->
          expr app.A.app_body;
          Option.iter expr app.A.app_on_start;
          Option.iter expr app.A.app_on_stop
        | A.DTest (t, _) -> expr t.A.test_body
        | A.DSetup (e, _) | A.DSetupAll (e, _) -> expr e
        | _ -> ())
      decls
  in
  if Hashtbl.length set_measure_elem > 0 then reject_set_measure_calls m.A.mod_decls;
  (* Determine which measures are non-negative (single pass; a measure depending
     only on already-classified ones, itself, and `len` is classified). *)
  measure_nonneg :=
    List.fold_left
      (fun known (name, fd) ->
        match fd.A.fn_clauses with
        | c :: _ when measure_body_nonneg name known c.A.fc_body -> name :: known
        | _ -> known)
      [] mfns;
  (* The termination graph, built at most once per module: for the measure
     gate below and for phase 2's metric plan (before the walk). *)
  March_refine.Prof.mark "register ADTs, sorts, measures";
  let term =
    match again with
    | Some pm -> pm.pm_term
    | None ->
      lazy (incr term_builds;
            Refine_term.analyze ?type_map ~entry_file:m.A.mod_name.A.span.A.file
              ~file_mod:m.A.mod_name.A.txt m.A.mod_decls)
  in
  if again = None then memo := Some { pm_in = m_in; pm_module = m; pm_term = term };
  warn_unknown_attributes errctx m.A.mod_decls;
  (* [check_module]'s whole-pass skip ([nothing_to_check]): the registration
     above is cheap, the passes after this one (division and overflow safety
     over a stdlib `cap no_panic` module) read it, and the unknown-attribute
     warning is syntactic; everything below works over the stdlib for a
     final walk that has nothing to find. *)
  if nothing_to_check then raise_notrace Nothing_to_check;
  March_refine.Prof.mark "unknown attrs";
  diverges_conflicts errctx term m.A.mod_decls all_mfns;
  (* Reflection, phase 1a (specs/2026-10-29-refinement-reflection-design.md
     §3): every function that passes R1-R9 and R11 gets a logic symbol and
     its guarded definition, read by the two-stage discharge.  Automatic
     (D1); `MARCH_REFLECT=0` turns it off (an A/B switch for the oracles and
     the timing budget, not a user setting). *)
  March_refine.Prof.mark "diverges_conflicts (forces term graph)";
  Reflect_state.reset ();
  Hashtbl.reset Reflect_state.hand_eq;
  (* Which `negate` a site applies (review C-3).  A literal `-2` is
     `negate(2)`, and a user `fn negate` in scope captures it, in program
     code and in a predicate alike; the termination graph resolved every such
     site.  A site it never saw (an annotation on a `let`, a lambda's type) is
     the builtin only when no `negate` is defined outside the stdlib nor in
     the site's own file. *)
  (let g = (Lazy.force term).Refine_term.graph in
   let tbl = Hashtbl.create 64 in
   let builtin = function Refine_term.S_builtin | Refine_term.S_impls _ -> true | _ -> false in
   List.iter
     (fun (st : Refine_term.site) -> if st.Refine_term.s_name = "negate" then Hashtbl.replace tbl st.Refine_term.s_span (builtin st.Refine_term.s_target))
     g.Refine_term.sites;
   List.iter (fun (sp, t) -> Hashtbl.replace tbl sp (builtin t)) g.Refine_term.pred_sites;
   let user_negate_files =
     Array.fold_left
       (fun acc (u : Refine_term.unit_) ->
         if Refine_term.bare u.Refine_term.u_name = "negate" then u.Refine_term.u_span.A.file :: acc else acc)
       [] g.Refine_term.units
   in
   let any_user = List.exists (fun f -> not (is_stdlib_source_file f)) user_negate_files in
   Reflect_state.negate_builtin_at :=
     fun sp ->
       match Hashtbl.find_opt tbl sp with
       | Some b -> b
       | None -> (not any_user) && not (List.mem sp.A.file user_negate_files));
  March_refine.Prof.mark "negate resolution";
  if !early_state = Early_untried && early_certs_on () && has_decreases m.A.mod_decls then begin
    let certified = early_metric_certs ~root ?type_map (Lazy.force term) m.A.mod_decls in
    List.iter (fun sp -> Hashtbl.replace Refine_reflect.seed_certs sp "metric") certified;
    early_spans := certified;
    let n = List.length certified in
    early_certified := !early_certified + n;
    early_state := Early_done n;
    if n > 0 && Sys.getenv_opt "MARCH_REFLECT_DEBUG" <> None then
      List.iter
        (fun (sp : A.span) ->
          Printf.eprintf "reflect-early: %s:%d: metric certificate decided before the encoder\n%!" sp.A.file
            sp.A.start_line)
        certified
  end;
  March_refine.Prof.mark "early metric certificates";
  let reflection_off = Sys.getenv_opt "MARCH_REFLECT" = Some "0" in
  let has_proof_blocks =
    reflection_off && Array.exists (fun (u : Refine_term.unit_) ->
      List.exists (fun (c : Refine_term.owner) ->
        let found = ref false in
        Refine_encode.iter_all (function
          | A.EProof ((A.PAssertBy _ | A.PExistsBy _), _) -> found := true
          | _ -> ()) c.o_body;
        !found) u.u_clauses) (Lazy.force term).graph.units
  in
  Hashtbl.reset Refine_reflect.proof_blocks;
  if not reflection_off || has_proof_blocks then begin
    Refine_reflect.install ~user_files:[] ~type_map (Lazy.force term) m.A.mod_decls;
    List.iter
      (fun (span, msg) -> Err.error ~code:Err.Code.internal_error errctx ~span msg)
      !Refine_reflect.install_errors;
    if reflection_off then Reflect_state.reset ()
  end;
  (* The first blocker of a function the encoder does not reflect, as
     (rule number, "R<k>:<text>"). *)
  March_refine.Prof.mark "Refine_reflect.install";
  let reflect_blocker (fd : A.fn_def) : (int * string) option =
    if not !Reflect_state.active then None
    else
      match Hashtbl.find_opt Refine_reflect.encoder_blocked fd.A.fn_name.A.span with
      | Some txt ->
        let k = try Scanf.sscanf txt "R%d:" Fun.id with _ -> 0 in
        Some (k, txt)
      | None -> None
  in
  let blocker_text (txt : string) =
    match String.index_opt txt ':' with Some i -> String.sub txt (i + 1) (String.length txt - i - 1) | None -> txt
  in
  (* `@[opaque]` (§2.5): with `@[measure]` it contradicts itself
     ([reflect_conflict]); on a function that would not be reflected anyway it
     does nothing ([attribute_no_effect]). *)
  let rec opaque_fns (ds : A.decl list) : A.fn_def list =
    List.concat_map
      (function
        | A.DFn (fd, _) when List.mem "opaque" fd.A.fn_attrs -> [ fd ]
        | A.DMod (_, _, inner, _) -> opaque_fns inner
        | _ -> [])
      ds
  in
  List.iter
    (fun (fd : A.fn_def) ->
      if List.mem "measure" fd.A.fn_attrs then
        Err.error ~code:Err.Code.reflect_conflict errctx ~span:fd.A.fn_name.A.span
          (Printf.sprintf
             "`%s` is marked both `@[opaque]` and `@[measure]`: `@[measure]` asks for the body to \
              be reflected into the logic and `@[opaque]` keeps it out. Remove one."
             fd.A.fn_name.A.txt)
      else
        match reflect_blocker fd with
        | Some (k, txt) when k < 9 ->
          Err.warning ~code:Err.Code.attribute_no_effect errctx ~span:fd.A.fn_name.A.span
            (Printf.sprintf
               "`@[opaque]` on `%s` has no effect: `%s` would not be reflected anyway (it %s)."
               fd.A.fn_name.A.txt fd.A.fn_name.A.txt (blocker_text txt))
        | _ -> ())
    (opaque_fns m.A.mod_decls);
  (* `@[reflect]` / `@[reflect(fuel: N)]` (§3.8): an assertion that the
     function is reflected, never a switch that turns reflection on (D1).
     A lemma's own `@[reflect]` is L5's (below). *)
  let rec reflect_fns (ds : A.decl list) : A.fn_def list =
    List.concat_map
      (function
        | A.DFn (fd, _)
          when List.exists (fun a -> a = "reflect" || a = "ghost" || String.starts_with ~prefix:"reflect:" a) fd.A.fn_attrs
               && not (List.mem "lemma" fd.A.fn_attrs) -> [ fd ]
        | A.DMod (_, _, inner, _) -> reflect_fns inner
        | _ -> [])
      ds
  in
  List.iter
    (fun (fd : A.fn_def) ->
      let name = fd.A.fn_name.A.txt and span = fd.A.fn_name.A.span in
      (* A ghost function is never compiled, so it exists only as its
         reflection: the same assertion, phrased for the keyword. *)
      let what = if List.mem "ghost" fd.A.fn_attrs then "ghost function" else "`@[reflect]` on" in
      let bad why = Err.error ~code:Err.Code.invalid_reflect errctx ~span (Printf.sprintf "%s `%s`: %s" what name why) in
      let payloads =
        List.filter_map
          (fun a -> if String.starts_with ~prefix:"reflect:" a then Some (String.sub a 8 (String.length a - 8)) else None)
          fd.A.fn_attrs
      in
      if List.mem "opaque" fd.A.fn_attrs then
        Err.error ~code:Err.Code.reflect_conflict errctx ~span
          (Printf.sprintf
             "`%s` is marked both `@[opaque]` and `@[reflect]`: `@[reflect]` asserts the body is \
              reflected into the logic and `@[opaque]` keeps it out. Remove one."
             name)
      else
        match
          List.find_map
            (fun p ->
              match String.split_on_char ':' p with
              | [ "fuel"; n ] -> (
                match int_of_string_opt n with
                | Some k when k >= 1 && k <= 8 -> None
                | _ ->
                  Some
                    (Printf.sprintf
                       "the fuel must be between 1 and 8, not %s (`@[opaque]` keeps a function out of \
                        the logic)"
                       n))
              | _ -> Some (Printf.sprintf "`%s` is not an argument it takes; write `@[reflect(fuel: N)]`" p))
            payloads
        with
        | Some why -> bad why
        | None -> (
          match reflect_blocker fd with
          (* Phase 5: a function taking functions is in the logic at each
             specialised call, with this fuel. *)
          | Some _ when Hashtbl.mem Refine_reflect.specialised span || Hashtbl.mem Refine_reflect.generic_spans span -> ()
          | Some (_, txt) -> bad (Printf.sprintf "`%s` is not reflected: it %s" name (blocker_text txt))
          | None -> ()))
    (reflect_fns m.A.mod_decls);
  (* `@[lemma]` (§4.2): L1, L2, L3 and L5; L4 needs the induction
     certificates, so it is decided where they are ([invalid_lemma_l4]). *)
  March_refine.Prof.mark "opaque/reflect attribute checks";
  Hashtbl.reset lemma_valid;
  Hashtbl.reset lemma_unadmitted;
  Hashtbl.reset lemma_call_sites;
  Hashtbl.reset proof_results;
  Hashtbl.reset proof_assertions;
  proof_depth := 0;
  Hashtbl.reset lemma_fact_spans;
  (match lemma_fns m.A.mod_decls with
   | [] -> ()
   | lemmas ->
     let by_span = Hashtbl.create 16 in
     List.iter (fun (fd : A.fn_def) -> Hashtbl.replace by_span fd.A.fn_name.A.span fd) lemmas;
     let g = (Lazy.force term).Refine_term.graph in
     Lemma_symbolic.reset g m;
     List.iter
       (fun (st : Refine_term.site) ->
         match st.Refine_term.s_target with
         | Refine_term.S_unit u when st.Refine_term.s_call && not (Hashtbl.mem g.Refine_term.ambiguous st.Refine_term.s_span) -> (
           match Hashtbl.find_opt by_span g.Refine_term.units.(u).Refine_term.u_span with
           | Some fd -> Hashtbl.replace lemma_call_sites st.Refine_term.s_span fd
           | None -> ())
         | _ -> ())
       g.Refine_term.sites);
  let lemma_err (fd : A.fn_def) rule why =
    Err.error ~code:Err.Code.invalid_lemma errctx ~span:fd.A.fn_name.A.span
      (Printf.sprintf "`%s` is not a valid lemma (L%d): %s" fd.A.fn_name.A.txt rule why)
  in
  List.iter
    (fun (fd : A.fn_def) ->
      match
        List.find_opt
          (fun a -> List.exists (fun x -> x = a || String.starts_with ~prefix:(a ^ ":") x) fd.A.fn_attrs)
          [ "opaque"; "reflect"; "measure"; "diverges"; "trusted"; "assume" ]
      with
      | Some a ->
        lemma_err fd 5 (Printf.sprintf "a lemma has no runtime existence, so `@[%s]` does not apply to it" a)
      | None -> (
        match lemma_post fd with
        | Error why -> lemma_err fd 1 why
        | Ok _ when Lemma_symbolic.requested fd && not (Lemma_symbolic.valid_shape fd) ->
          lemma_err fd 1 "a symbolic proof needs parameters and a single unit body"
        | Ok _ when Lemma_reduce.requested fd && not (Lemma_reduce.valid_shape fd) ->
          lemma_err fd 1 "a reduction proof needs a closed theorem and a single unit body"
        | Ok _ when lemma_rebound_param fd <> None ->
          lemma_err fd 2
            (Printf.sprintf
               "it binds `%s` again; the theorem is about the parameter `%s` as passed in, so its body \
                may not reuse that name (rename the inner binding)"
               (Option.get (lemma_rebound_param fd)) (Option.get (lemma_rebound_param fd)))
        | Ok _ -> (
          match Hashtbl.find_opt Refine_reflect.lemma_blocked fd.A.fn_name.A.span with
          | Some (2, why) ->
            lemma_err fd 2 (Printf.sprintf "it %s; a lemma never runs, so its body must be total and pure" why)
          | Some (k, why) ->
            lemma_err fd k
              (Printf.sprintf "it %s; a lemma may call only reflected functions, other lemmas, constructors \
                               and builtins the logic knows" why)
          | None -> Hashtbl.replace lemma_valid fd.A.fn_name.A.span ())))
    (lemma_fns m.A.mod_decls);
  List.iter
    (fun (sp, name) ->
      Err.error ~code:Err.Code.invalid_lemma errctx ~span:sp
        (Printf.sprintf "the lemma `%s` is used as a value (L5): a lemma has no runtime existence, so it \
                         can only be called" name))
    (List.rev !Refine_reflect.lemma_value_uses);
  (* The manifest (above): digests of every lemma, admission of the stdlib
     ones whose entry matches. *)
  Hashtbl.reset lemma_manifest_ok;
  Hashtbl.reset lemma_unvouched;
  Hashtbl.reset lemma_digest;
  (match lemma_fns_q m.A.mod_decls with
   | [] -> ()
   | lemmas ->
     let g = (Lazy.force term).Refine_term.graph in
     (* Thousands of lemmas share source files. Hash each file once per
        pass, then bind its name and digest into every dependent entry. *)
     let file_digests = Hashtbl.create 128 in
     let file_digest f =
       match Hashtbl.find_opt file_digests f with
       | Some d -> d
       | None ->
         let d = try Digest.file f with Sys_error _ -> Digest.string ("<unreadable " ^ f ^ ">") in
         let entry = Filename.basename f ^ "\x00" ^ Digest.to_hex d in
         Hashtbl.replace file_digests f entry;
         entry
     in
     (* The call sites by source unit, indexed once: each lemma used to
        filter the whole list.  Filled back to front, so [Hashtbl.find_all]
        returns them in list order. *)
     let sites_by_src : (int, int) Hashtbl.t = Hashtbl.create 1024 in
     List.iter
       (fun (st : Refine_term.site) ->
         match st.Refine_term.s_target with
         | Refine_term.S_unit v -> Hashtbl.add sites_by_src st.Refine_term.s_src v
         | _ -> ())
       (List.rev g.Refine_term.sites);
     let manifests = Hashtbl.create 2 in
     let manifest_for file =
       let path =
         match Sys.getenv_opt "MARCH_LEMMA_MANIFEST" with
         | Some p when p <> "" -> p
         | _ -> Filename.concat (Filename.dirname file) manifest_name
       in
       match Hashtbl.find_opt manifests path with
       | Some m -> m
       | None ->
         let m = Hashtbl.create 4096 in
         List.iter (fun row -> Hashtbl.replace m row ()) (read_manifest path);
         Hashtbl.replace manifests path m;
         m
     in
     (* The files of an SCC and of everything it reaches, once per SCC: the
        lemmas of one file name the same callees over and over, and each one
        used to walk the graph from every callee again
        ([Refine_term.reachable_sccs]) only to collect these files.  The SCCs
        form a DAG, so a set per SCC, built from its successors' sets. *)
     let module FS = Set.Make (String) in
     (* The calls of `hash` that dispatch to an [impl Hash].  The logic reads
        `hash` as an unknown function ([Refine_reflect.hash_ops]), so no impl's
        body can change a proof, and the digest does not follow these edges:
        a program with its own `impl Hash` keeps the stdlib's manifest entries.
        A `hash` that resolves to a function (a module that declares its own)
        is an ordinary edge and stays in the digest. *)
     let hash_dispatch : (int * A.span, unit) Hashtbl.t = Hashtbl.create 64 in
     List.iter
       (fun (st : Refine_term.site) ->
         match st.Refine_term.s_target with
         | Refine_term.S_impls _ when List.mem st.Refine_term.s_name Refine_reflect.hash_ops ->
           Hashtbl.replace hash_dispatch (st.Refine_term.s_src, st.Refine_term.s_span) ()
         | _ -> ())
       g.Refine_term.sites;
     let closure_files : (int, FS.t) Hashtbl.t = Hashtbl.create 256 in
     let rec files_from si =
       match Hashtbl.find_opt closure_files si with
       | Some fs -> fs
       | None ->
         let members = g.Refine_term.sccs.(si) in
         let own =
           List.fold_left (fun acc v -> FS.add g.Refine_term.units.(v).Refine_term.u_span.A.file acc) FS.empty members
         in
         (* Before the successors: a cycle cannot happen between SCCs, and
            an edge back into [si] is skipped below. *)
         Hashtbl.replace closure_files si own;
         let all =
           List.fold_left
             (fun acc u ->
               List.fold_left
                 (fun acc (e : Refine_term.edge) ->
                   let d = g.Refine_term.scc_of.(e.Refine_term.e_dst) in
                   if d = si || Hashtbl.mem hash_dispatch (e.Refine_term.e_src, e.Refine_term.e_span) then acc
                   else FS.union acc (files_from d))
                 acc g.Refine_term.out.(u))
             own members
         in
         Hashtbl.replace closure_files si all;
         all
     in
     (* The predicate sites by file and line: each lemma used to filter its
        file's whole list for the lines of its own body. *)
     let preds_at : (string * int, int) Hashtbl.t = Hashtbl.create 1024 in
     List.iter
       (fun ((psp : A.span), tgt) ->
         match tgt with
         | Refine_term.S_unit v -> Hashtbl.add preds_at (psp.A.file, psp.A.start_line) v
         | _ -> ())
       g.Refine_term.pred_sites;
     List.iter
       (fun (qname, (fd : A.fn_def)) ->
         let sp = fd.A.fn_name.A.span in
         match Refine_term.unit_at g sp with
         | None -> ()
         | Some u ->
           (* Every unit the lemma's body calls (its asserts included, which
              are sites but not edges) or its theorem names, and what those
              reach. *)
           let body_end =
             match fd.A.fn_clauses with
             | c :: _ -> (March_typecheck.Typecheck.span_of_expr c.A.fc_body).A.start_line
             | [] -> sp.A.start_line
           in
           let direct =
             let acc = ref (Hashtbl.find_all sites_by_src u.Refine_term.u_id) in
             for line = sp.A.start_line to body_end do
               acc := Hashtbl.find_all preds_at (sp.A.file, line) @ !acc
             done;
             !acc
           in
           let files =
             FS.elements
               (List.fold_left
                  (fun acc v -> FS.union acc (files_from g.Refine_term.scc_of.(v)))
                  (FS.singleton sp.A.file)
                  (u.Refine_term.u_id :: direct))
             (* An entry path can be relative while its dependencies
                use the compiler's absolute stdlib root. Order by the
                same filenames we encode, retaining every distinct path. *)
             |> List.stable_sort (fun a b -> String.compare (Filename.basename a) (Filename.basename b))
           in
           let digest =
             Digest.to_hex
               (Digest.string
                  (String.concat "\x00"
                     ("files-v2" :: qname :: List.map file_digest files)))
           in
           Hashtbl.replace lemma_digest sp digest;
           if March_typecheck.Typecheck_builtins.file_is_stdlib sp.A.file
              && (!manifest_off || not (Hashtbl.mem (manifest_for sp.A.file) (qname, digest)))
           then Hashtbl.replace lemma_unvouched sp ();
           if (not !manifest_off)
              && March_typecheck.Typecheck_builtins.file_is_stdlib sp.A.file
              && Hashtbl.mem lemma_valid sp
              && Hashtbl.mem (manifest_for sp.A.file) (qname, digest)
           then Hashtbl.replace lemma_manifest_ok sp ())
       lemmas);
  (* §4.5: erasing a lemma call erases its arguments, so each must be a
     reflectable term, one with no effect that always finishes: a variable, a
     literal, a constructor or tuple of such terms, or a call of a reflected
     function or of a builtin the logic knows.  With reflection off nothing is
     known reflected, so any call is refused. *)
  (match lemma_fns m.A.mod_decls with
   | [] -> ()
   | _ ->
     let g = (Lazy.force term).Refine_term.graph in
     let site_at = Hashtbl.create 64 in
     List.iter (fun (st : Refine_term.site) -> Hashtbl.replace site_at st.Refine_term.s_span st) g.Refine_term.sites;
     (* In a lemma nothing runs, so a function defined for any function is as
        pure there as the function it is given, which the lemma takes to be. *)
     let in_lemma src = List.mem "lemma" g.Refine_term.units.(src).Refine_term.u_attrs in
     let reflected src u =
       !Reflect_state.active
       && ((not (Hashtbl.mem Refine_reflect.encoder_blocked g.Refine_term.units.(u).Refine_term.u_span))
           || (in_lemma src && Hashtbl.mem Refine_reflect.generic_units u))
       && not (List.mem "lemma" g.Refine_term.units.(u).Refine_term.u_attrs)
     in
     let rec pure src (e : A.expr) : (string * A.span) option =
       let pure = pure src in
       match e with
       | A.EVar _ | A.ELit _ -> None
       | A.EAnnot (x, _, _) -> pure x
       | A.ECon (_, args, _) | A.ETuple (args, _) -> List.find_map pure args
       | A.EApp (A.EVar f, args, sp) -> (
         let ok =
           match Hashtbl.find_opt site_at sp with
           | Some { Refine_term.s_target = Refine_term.S_unit u; _ } -> reflected src u
           | Some { Refine_term.s_target = Refine_term.S_builtin; _ } ->
             List.mem f.A.txt Refine_reflect.table_ops || List.mem f.A.txt Refine_reflect.comparison_ops
           | _ -> false
         in
         if ok then List.find_map pure args else Some (f.A.txt, sp))
       | _ -> Some ("an expression", A.dummy_span)
     in
     Hashtbl.iter
       (fun sp (lfd : A.fn_def) ->
         match Hashtbl.find_opt site_at sp with
         | Some st -> (
           match List.find_map (pure st.Refine_term.s_src) st.Refine_term.s_args with
           | Some (what, _) ->
             Err.error ~code:Err.Code.lemma_argument_impure errctx ~span:sp
               (Printf.sprintf
                  "the argument of this call of the lemma `%s` is not a pure term: lemma calls are \
                   removed before the program runs, so erasing it would also erase `%s`. Bind it to a \
                   name first."
                  lfd.A.fn_name.A.txt what)
           | None -> ())
         | None -> ())
       lemma_call_sites);
  (* An unfolding-tier measure must be reflected (§5.2, option A).  A sort
     the encoding cannot model (R8: an undeclared or unencodable type) is
     not an error, as it never was: the measure is simply not reflected. *)
  List.iter
    (fun (name, (fd : A.fn_def)) ->
      if not (List.mem "opaque" fd.A.fn_attrs) then
        match reflect_blocker fd with
        | Some (8, _) -> ()
        | Some (k, txt) ->
          let why =
            if k = 2 && Refine_term.uncertified (Lazy.force term) fd.A.fn_name.A.span then
              "is not structurally recursive (every recursive call must be on a component of the \
               matched parameter)"
            else "is not reflected: it " ^ blocker_text txt
          in
          Err.error ~code:Err.Code.invalid_measure errctx ~span:fd.A.fn_name.A.span
            (Printf.sprintf "@[measure] `%s` %s" name why)
        | None -> ())
    (List.rev !unfold_measures);
  March_refine.Prof.mark "lemma gates L1-L3,L5, manifest";
  if measure_axioms then begin
    (* Measure symbols are not module-qualified, so two `@[measure]`s with one
       name (a user's and a stdlib module's) would each emit a `declare-fun`
       for it, and z3 rejects every query that attaches the preamble.  Neither
       is axiomatised; their predicates skip, which only loses proofs
       (specs/todos/2026-09-15-refine-sort-and-measure-names-unqualified.md —
       a global-preamble-attachment / z3-perf hazard was found when a
       "resolve the ambiguous bare name to one preferred declarant" scheme
       was tried instead: EVERY unrelated call site sharing the bare name,
       including the LOSING declarant's own internal recursive calls,
       silently picked up the winner's axioms, which can attach a heavy
       quantified preamble to queries that have nothing to do with it and
       made z3 grind for minutes on a small fixture. Excluding both from
       axiomatisation, as here, is the only variant proven safe so far). *)
    let mfns =
      List.filter
        (fun (name, _) -> List.length (List.filter (fun (n, _) -> n = name) mfns) = 1)
        mfns
    in
    build_measure_preamble mfns;
    build_type_preamble ();
    (* M-b soundness gate: a `@[measure]` must be a total, terminating, pure
       function, else its axioms would be unsound.  Emit a hard error per
       violation (filtered to user files by the caller, like every diagnostic). *)
    (* Termination is a property of the measure's whole call-graph SCC, not of
       its self-calls alone (termination design §6, phase 1): `ma(Z) -> mb(Z)
       -> ma(Z) + 1` is a cycle no self-call shows (c4).  So a measure whose
       SCC [Refine_term] does not certify structural also fails the gate, with
       the self-call rule's own wording; the self-call rule is kept, so the
       union is never weaker than before.  The graph is built only when there
       is a measure to gate. *)
    let not_structural =
      "is not structurally recursive (every recursive call must be on a component of \
       the matched parameter)"
    in
    List.iter
      (fun (_name, fd) ->
        let msgs = measure_gate_errors fd in
        let msgs =
          if (not (List.mem not_structural msgs))
             && (not (List.mem "diverges" fd.A.fn_attrs))  (* [diverges_conflict] says it *)
             && Refine_term.uncertified (Lazy.force term) fd.A.fn_name.A.span
          then msgs @ [ not_structural ]
          else msgs
        in
        (* The gate is R1-R9 now (§5.2): it follows callees.  The syntactic
           rules above keep their wording; a function they pass that the
           reflection analysis still blocks names the first blocker. *)
        let msgs =
          if msgs <> [] || List.mem "diverges" fd.A.fn_attrs || List.mem "opaque" fd.A.fn_attrs then msgs
          else
            match reflect_blocker fd with
            | Some (2, _) when Refine_term.uncertified (Lazy.force term) fd.A.fn_name.A.span -> [ not_structural ]
            (* A sort outside the encoding (an undeclared type) falls back to
               symbolic reasoning, as before: not an error. *)
            | Some (8, _) -> msgs
            | Some (_, txt) -> [ "is not reflected: it " ^ blocker_text txt ]
            | None -> msgs
        in
        List.iter
          (fun msg ->
            Err.error ~code:Err.Code.invalid_measure errctx ~span:fd.A.fn_name.A.span
              (Printf.sprintf "@[measure] `%s` %s" fd.A.fn_name.A.txt msg))
          msgs)
      mfns;
    (* `@[abstraction(elts)]` / `@[abstraction(keys)]` (2026-11-08): an
       axiomatised measure over one of the module's datatypes stands for the
       built-in measure on that type, inside its module only
       ([Refine_post.abstraction_measure]). *)
    Hashtbl.reset Refine_post.abstractions;
    List.iter
      (fun (modpath, (fd : A.fn_def)) ->
        List.iter
          (fun a ->
            match String.index_opt a ':' with
            | Some i when String.sub a 0 i = "abstraction" -> (
              let bm = String.sub a (i + 1) (String.length a - i - 1) in
              let err msg =
                Err.error ~code:Err.Code.invalid_measure errctx ~span:fd.A.fn_name.A.span
                  (Printf.sprintf "@[abstraction(%s)] on `%s` %s" bm fd.A.fn_name.A.txt msg)
              in
              if not (List.mem "measure" fd.A.fn_attrs) then
                err "needs @[measure]: the attribute names the measure that stands for the built-in one"
              else if not (is_builtin_set_measure bm) then
                err "names no built-in set measure; the ones it can stand for are `elts` and `keys`"
              else
                match fd.A.fn_clauses with
                | [ { A.fc_params = [ A.FPNamed { A.param_ty = Some (A.TyCon (tn, targs)); _ } ]; _ } ]
                  when not (String.contains tn.A.txt '.') ->
                  if is_axiom_measure fd.A.fn_name.A.txt then
                    Hashtbl.replace Refine_post.abstractions
                      (adt_sort_name ~arity:(List.length targs) tn.A.txt)
                      (bm, fd.A.fn_name.A.txt, modpath)
                  else err "is not axiomatised, so it cannot stand for the built-in measure"
                | _ -> err "must take one parameter whose type is a datatype of its own module")
            | _ -> ())
          fd.A.fn_attrs)
      (collect_abstraction_fns m.A.mod_decls);
    (* Scalar-field measure notice.  A measure reading a scalar constructor
       field (`Array.length` reading `PVec`'s count) is axiomatised correctly;
       since 2026-09-13 (P3 design §4a) call-site reflection places that field
       CONCRETELY when the constructor's actual is a value the checker can see,
       so the measure proves over a literal.  Over an OPAQUE value (a parameter,
       a call result) the field is still a fresh constant, and only a guard
       or refinement over the measure application itself (`if i <
       Array.length(v)`) can decide a contract using it.  Before §4a the
       field was always erased and this warning said "never proved or
       refuted", which cost a full investigation to find on `Array.length`;
       it now says exactly when the measure is decidable.

       Kept under [measure_axioms] deliberately: the detection reads the arm
       shapes only [build_measure_preamble] computes, and after §4a the notice
       is advisory (the measure works on literals), so factoring the detection
       out to hoist it was not worth the duplication (§4c, reconsidered).

       A WARNING, not an error: the measure is sound and its predicates remain
       legal vocabulary, so nothing that compiles today stops compiling.  It
       changes no verdict. *)
    List.iter
      (fun (name, fd) ->
        if Hashtbl.mem measure_scalar_field_dep name then
          Err.warning ~code:Err.Code.measure_scalar_field errctx ~span:fd.A.fn_name.A.span
            (Printf.sprintf
               "@[measure] `%s` reads a constructor field that is not itself a \
                data type: its value is known at a call site only when the \
                constructor is built from values the checker can see; over an \
                opaque value, a contract using it is decided only by a guard or \
                refinement over the measure itself."
               name))
      mfns
  end;
  March_refine.Prof.mark "measure axioms";
  let defs = collect_all_defs m.A.mod_decls in
  reset_param_tables ();
  collect_param_tables m.A.mod_decls;
  compute_safety ();
  handler_sigs := collect_handler_sigs m.A.mod_decls;
  ctor_sigs := collect_ctor_sigs m.A.mod_decls;
  impl_sigs := collect_impl_sigs m.A.mod_decls;
  (* Only POSITIVELY VERIFIED postconditions may be assumed at call sites.
     Termination phase 3: once the IH-free rounds stall, [ih_prepare]
     certifies the recursive SCCs the induction hypothesis may serve, and
     the gate admits each one atomically.  [ih_spans] stays set for the
     element-return gate and the walk (the self-call hypotheses read it),
     and is cleared when this function returns. *)
  March_refine.Prof.mark "collect defs, param tables, sigs";
  Hashtbl.reset ih_spans;
  Refine_post.lemma_verdict := (fun ~root _ fd -> lemma_scratch_verdict ~root defs fd);
  Refine_post.post_walk_verdict := (fun ~root _ fd -> post_scratch_verdict ~root defs fd);
  (* Resolve the original call site before consulting the live postcondition
     gate. A shadowing local or a dispatch may have the same spelling as a
     proved module function and must not borrow its contract. *)
  let opaque_record_calls = lazy (
    let module RT = Refine_term in
    let graph = (Lazy.force term).RT.graph in
    let sites = Hashtbl.create 32 in
    let top_names = Hashtbl.create 32 in
    Array.iter (fun (unit : RT.unit_) ->
      if unit.u_kind = RT.Top then Hashtbl.add top_names unit.u_name ()) graph.units;
    List.iter (fun (site : RT.site) ->
      if site.s_call then Hashtbl.add sites site.s_span site.s_target) graph.sites;
    graph, sites, top_names)
  in
  Refine_post.record_post_lookup := (fun span args ->
    let module RT = Refine_term in
    let graph, sites, top_names = Lazy.force opaque_record_calls in
    match Hashtbl.find_all sites span with
    | [RT.S_unit id] when not (Hashtbl.mem graph.ambiguous span) ->
      let unit = graph.units.(id) in
      (match Hashtbl.find_opt defs unit.u_name with
       | Some (Some sg)
         when unit.u_kind = RT.Top && List.mem "opaque" unit.u_attrs
              && not (List.mem "assume" unit.u_attrs)
              && Hashtbl.find_all top_names unit.u_name = [()]
              && sg.ret_ty = unit.u_ret
              && List.length unit.u_clauses = 1
              && List.length sg.param_tys = List.length args
              (* This path does not discharge any callee preconditions. *)
              && sg.refined = []
              && List.for_all (function Some ty -> not (ty_has_refinement ty) | None -> false) sg.param_tys ->
         (match instantiate_ret sg args with
          | Some (binder, predicate, Some sort) when is_record_sort sort -> Some (binder, predicate, sort)
          | _ -> None)
       | _ -> None)
    | _ -> None);
  Fun.protect ~finally:(fun () ->
      Hashtbl.reset ih_spans;
      Refine_post.record_post_lookup := (fun _ _ -> None);
      Refine_post.lemma_verdict := (fun ~root:_ _ _ -> false);
      Refine_post.post_walk_verdict := fun ~root:_ _ _ -> false) @@ fun () ->
  let ih_eligible : (A.span, unit) Hashtbl.t = Hashtbl.create 8 in
  lemma_rows := [];
  lemma_defs := [];
  (* A refuted lemma theorem is confirmed by evaluating it, in the
     interpreter, on the model's values for the lemma's parameters. *)
  let lemmas_q = lemma_fns_q m.A.mod_decls in
  Hashtbl.reset Refine_call.lemma_refuted;
  Refine_call.lemma_counterexample :=
    (fun (fd : A.fn_def) model ->
        match fd.A.fn_clauses, lemma_post fd with
        | [ c ], Ok (_, p) -> (
          match Witness.annotated_params (List.map Witness.clause_param c.A.fc_params) with
          | Some params when List.for_all Witness.witness_safe_param params -> (
            match Witness.decode_model ~params ~model with
            | Some args when Witness.admissible ~params args -> (
              let scope =
                List.find_map (fun (q, def) ->
                  if def != fd then None
                  else Option.map (fun i -> String.sub q 0 (i + 1)) (String.rindex_opt q '.'))
                  lemmas_q
              in
              match Witness.eval_classified ?scope ~bindings:args p with
              | Witness.C_ret (March_eval.Eval_types.VBool false) ->
                Some
                  (String.concat ", "
                     (List.map
                        (fun (n, v) -> n ^ " = " ^ Option.value ~default:"?" (Witness.render_value v))
                        args))
              | _ -> None)
            | _ -> None)
          | _ -> None)
        | _ -> None);
  lemma_called := [];
  manifest_rows := [];
  March_refine.Prof.mark "lemma setup";
  gate_unverified_posts_ih ~root
    ~allow:(fun name (fd : A.fn_def) ->
      let span = fd.A.fn_name.A.span in
      if Hashtbl.mem lemma_manifest_ok span then Proof_trust.allow Proof_trust.Cached_lemma name span
      else if is_assumed fd && not (List.mem "lemma" fd.A.fn_attrs) then
        Proof_trust.allow Proof_trust.Assumed_return name span
      else true)
    ~settled:(fun (fd : A.fn_def) -> Hashtbl.mem lemma_manifest_ok fd.A.fn_name.A.span)
    ~ih:(fun pending ->
      let groups = ih_prepare ~root ?type_map term defs m.A.mod_decls pending in
      List.iter
        (fun (g : ih_group) ->
          List.iter (fun (_, _, (fd : A.fn_def), _) -> Hashtbl.replace ih_eligible fd.A.fn_name.A.span ()) g.ig_items)
        groups;
      groups)
    errctx defs m.A.mod_decls;
  (* L4 (§4.2): a recursive lemma the gate did not admit, and whose SCC no
     certificate made eligible for the induction hypothesis, cannot be a
     proof by induction. *)
  (* The spans of the recursive units, collected once: each lemma used to scan
     every unit for its own. *)
  let recursive_spans : (A.span, unit) Hashtbl.t Lazy.t =
    lazy
      (let g = (Lazy.force term).Refine_term.graph in
       let t = Hashtbl.create 256 in
       Array.iter
         (fun (u : Refine_term.unit_) ->
           if Refine_term.is_recursive g u.Refine_term.u_id then Hashtbl.replace t u.Refine_term.u_span ())
         g.Refine_term.units;
       t)
  in
  (* Indexes over [defs], [lemmas_q] and [lemma_call_sites], so the loop below
     does not scan all three per lemma. A hash only narrows the candidates;
     physical equality still decides. *)
  let index_by key items =
    let t = Hashtbl.create 256 in
    List.iter (fun x -> Hashtbl.add t (key x) x) items;
    fun k test -> List.find_opt test (Hashtbl.find_all t k)
  in
  let fn_span (fd : A.fn_def) = fd.A.fn_name.A.span in
  let admitted_pred =
    index_by Hashtbl.hash
      (Hashtbl.fold
         (fun _ v acc -> match v with Some { ret = Some (_, p); _ } -> p :: acc | _ -> acc) defs [])
  in
  (* [find_all] returns the newest binding first; add in reverse to keep the
     first match of [lemmas_q]. *)
  March_refine.Prof.mark "gate_unverified_posts_ih";
  let named_lemma = index_by (fun (_, fd) -> fn_span fd) (List.rev lemmas_q) in
  let called_lemma = index_by fn_span (Hashtbl.fold (fun _ l acc -> l :: acc) lemma_call_sites []) in
  List.iter
    (fun (fd : A.fn_def) ->
      let sp = fd.A.fn_name.A.span in
      let admitted =
        match Refine_post.assumed_return fd with
        | Some p -> admitted_pred (Hashtbl.hash p) (fun p1 -> p1 == p) <> None
        | None -> false
      in
      let recursive = Hashtbl.mem (Lazy.force recursive_spans) sp in
      let qname = match named_lemma sp (fun (_, f) -> f == fd) with Some (q, _) -> q | None -> fd.A.fn_name.A.txt in
      let digest = Digest.to_hex (Digest.string (Marshal.to_string (fd.A.fn_ret_ty, fd.A.fn_clauses) [ Marshal.No_sharing ])) in
      lemma_rows := (sp.A.file, qname, digest, admitted && Hashtbl.mem lemma_valid sp) :: !lemma_rows;
      if admitted && Hashtbl.mem lemma_valid sp && March_typecheck.Typecheck_builtins.file_is_stdlib sp.A.file then
        Option.iter (fun d -> manifest_rows := (qname, d) :: !manifest_rows) (Hashtbl.find_opt lemma_digest sp);
      if called_lemma sp (fun l -> l == fd) <> None then
        lemma_called := (sp.A.file, qname) :: !lemma_called;
      if Hashtbl.mem lemma_valid sp && recursive && (not admitted) && not (Hashtbl.mem ih_eligible sp) then begin
        Hashtbl.remove lemma_valid sp;
        Err.error ~code:Err.Code.invalid_lemma errctx ~span:sp
          (Printf.sprintf
             "`%s` is not a valid lemma (L4): it is recursive, and the checker cannot prove the recursion \
              terminates, so its recursive call cannot serve as the induction hypothesis"
             fd.A.fn_name.A.txt)
      end)
    (lemma_fns m.A.mod_decls);
  lemma_defs :=
    List.filter_map
      (fun (q, (fd : A.fn_def)) ->
        let sp = fd.A.fn_name.A.span in
        if Hashtbl.mem lemma_valid sp then begin
          let admitted = List.exists (fun (f, n, _, a) -> a && f = sp.A.file && n = q) !lemma_rows in
          if not admitted then Hashtbl.replace lemma_unadmitted sp ();
          Some (q, fd, admitted)
        end
        else None)
      lemmas_q;
  March_refine.Prof.mark "lemma L4";
  ret_elem_demand := None;
  gate_elem_returns ~root defs m.A.mod_decls;
  (* Termination, phase 2 (design §3.3-§3.5, §9): plan the metric
     obligations of every DEMANDED recursive SCC (one carrying
     `@[decreases]`, or user code under `--termination-report`) before the
     walk, which discharges them at their calls ([term_sites]); decide the
     certificates after it.  Report-only (D2): nothing here feeds the
     induction hypothesis, and no SCC is planned in a module with no
     annotation unless the report asked for it. *)
  March_refine.Prof.mark "gate_elem_returns";
  Hashtbl.reset Refine_term.last_certs;
  Hashtbl.reset Refine_term.last_inferred;
  Hashtbl.reset Refine_term.last_inferred_exprs;
  Hashtbl.reset term_verdicts;
  let total_tbl = cap_unit_spans "total" m.A.mod_decls in
  let has_total = Hashtbl.fold (fun _ v acc -> v || acc) total_tbl false in
  let plan_termination ~check_all =
    let t = Lazy.force term in
    let g = t.Refine_term.graph in
    let in_total (u : Refine_term.unit_) =
      let top = g.Refine_term.units.(u.Refine_term.u_top) in
      Option.value ~default:false (Hashtbl.find_opt total_tbl u.Refine_term.u_span)
      || Option.value ~default:false (Hashtbl.find_opt total_tbl top.Refine_term.u_span)
    in
    (* Demand (§9): user code under the report, every unit of a `cap total`
       list, and (phase 4) every SCC either reaches, whose certificate the
       "may diverge" inference reads. *)
    let roots =
      Array.to_list g.Refine_term.units
      |> List.filter (fun (u : Refine_term.unit_) ->
             (check_all && not (is_stdlib_source_file u.Refine_term.u_span.A.file))
             || in_total u
             || match !Refine_term.infer_demand with
                | Some f -> f u.Refine_term.u_span
                | None -> false)
    in
    let demand = Hashtbl.create 64 in
    List.iter
      (fun (u : Refine_term.unit_) ->
        let si = g.Refine_term.scc_of.(u.Refine_term.u_id) in
        if not (Hashtbl.mem demand si) then begin
          Hashtbl.replace demand si ();
          List.iter (fun r -> Hashtbl.replace demand r ()) (Refine_term.reachable_sccs g si)
        end)
      roots;
    let pl =
      Refine_term.plan_metrics ?type_map ~is_measure
        ~demanded:(fun u -> Hashtbl.mem demand g.Refine_term.scc_of.(u.Refine_term.u_id))
        t
    in
    (t, pl, in_total)
  in
  let term_plan =
    if !Refine_term.check_all || has_decreases m.A.mod_decls || has_total
       || !Refine_term.infer_demand <> None
    then begin
      let t, pl, in_total = plan_termination ~check_all:!Refine_term.check_all in
      List.iter
        (fun (span, msg) ->
          Err.error ~code:Err.Code.invalid_decreases errctx ~span ("`@[decreases]`: " ^ msg))
        pl.Refine_term.pl_invalid;
      List.iter
        (fun u ->
          let un = t.Refine_term.graph.Refine_term.units.(u) in
          Err.warning ~code:Err.Code.attribute_no_effect errctx ~span:un.Refine_term.u_span
            (Printf.sprintf
               "`@[decreases]` on `%s` has no effect: `%s` is not recursive, so there is no \
                recursive call for the metric to decrease at."
               un.Refine_term.u_name un.Refine_term.u_name))
        pl.Refine_term.pl_no_effect;
      term_sites := pl.Refine_term.pl_sites;
      Some (t, pl, in_total)
    end
    else None
  in
  (* Always walk: a function may have a refined *return* (postcondition) even
     with no refined parameters, so it won't appear in [defs]. *)
  March_refine.Prof.mark "plan termination";
  let hidden = final_hidden ~audit skip_stdlib_bodies in
  (* Reuse the normal metric verdicts and check any report-only sites with
     the same path facts during the walk. If two different metrics share a
     span, the scratch recheck must use the report's metric there. *)
  let report_plan =
    Option.bind reflect_certs (fun out ->
      out := None;
      if Option.is_some hidden then None else
      let t, pl, _ = plan_termination ~check_all:true in
      let extra = Hashtbl.create 16 in
      let compatible =
        Hashtbl.fold
          (fun sp site acc ->
            match Hashtbl.find_opt !term_sites sp with
            | Some checked -> acc && checked = site
            | None -> Hashtbl.replace extra sp site; acc)
          pl.Refine_term.pl_sites true
      in
      if compatible then Some (out, t, pl, { sites = extra; needs_recheck = false }) else None)
  in
  report_metrics := Option.map (fun (_, _, _, report) -> report) report_plan;
  Fun.protect ~finally:(fun () ->
      term_sites := Hashtbl.create 1;
      report_metrics := None) (fun () ->
      Refine_actor_effect.with_graph (Lazy.force term).Refine_term.graph
        (fun () -> Refine_actor_delivery.with_definitions m.A.mod_decls
          (fun () -> walk_final ~root errctx defs ~hidden m.A.mod_decls)));
  March_refine.Prof.mark "final walk";
  let finish t pl =
    Refine_term.finish t pl ~verdicts:(fun sp ->
        Option.value ~default:[] (Hashtbl.find_opt term_verdicts sp))
  in
  let save_certs t certs table =
    let g = t.Refine_term.graph in
    Array.iter
      (fun (u : Refine_term.unit_) ->
        let c = certs.(g.Refine_term.scc_of.(u.Refine_term.u_id)) in
        if c <> "" then Hashtbl.replace table u.Refine_term.u_span c)
      g.Refine_term.units
  in
  Option.iter (fun (out, t, pl, report) ->
    if not report.needs_recheck then begin
      let certs, _ = finish t pl in
      let g = t.Refine_term.graph in
      (* A newly proved metric can admit a definition to the SMT encoder.
         Let the report recheck with that definition available. *)
      let added_certificate = Hashtbl.fold (fun _ site acc ->
        acc || certs.(g.Refine_term.scc_of.(site.Refine_term.ms_edge.Refine_term.e_src)) = "metric")
        report.sites false
      in
      if not added_certificate then begin
        let table = Hashtbl.create 16 in
        save_certs t certs table;
        out := Some table
      end
    end) report_plan;
  Hashtbl.reset Refine_term.last_divergence;
  (match term_plan with
   | None -> ()
   | Some (t, pl, in_total) ->
     let certs, fails = finish t pl in
     let g = t.Refine_term.graph in
     save_certs t certs Refine_term.last_certs;
     (* Phase 5 (§3.5): only under `--refine-infer` or `--termination-report`
        ([Refine_term.infer]); a plain `--check` never infers.  Targets: an
        SCC left uncertified for a reason a metric could fix, with a member in
        user code (or, under `--refine-infer`, one its demand accepts).
        Before [report_termination], whose note names the metric found. *)
     if !Refine_term.infer then begin
       let target (u : Refine_term.unit_) =
         match !Refine_term.infer_demand with
         | Some f -> f u.Refine_term.u_span
         | None -> not (is_stdlib_source_file u.Refine_term.u_span.A.file)
       in
       let targets =
         List.filter
           (fun si ->
             inferable_cert certs.(si)
             && List.exists (fun u -> target g.Refine_term.units.(u)) g.Refine_term.sccs.(si))
           (List.init (Array.length certs) Fun.id)
       in
       if targets <> [] then
         record_inferred t
           (infer_metrics ~root ?type_map t defs m.A.mod_decls ~targets
              ~tried:(fun u -> pl.Refine_term.pl_metric.(u)))
     end;
     let vtbl = verified_fn_spans m.A.mod_decls in
     let reported =
       report_termination errctx t certs fails ~strict:(fun sp ->
           Option.value ~default:false (Hashtbl.find_opt vtbl sp)
           || Option.value ~default:false (Hashtbl.find_opt total_tbl sp))
     in
     (* Phase 4: "may diverge", inferred upward (D4), for the report and
        `cap total`.  An SCC the plan did not reach keeps its phase-1
        certificate. *)
     let cert_of si =
       if certs.(si) <> "" then certs.(si) else Refine_term.cert_name t.Refine_term.certs.(si)
     in
     let dv = Refine_term.divergence g ~cert_of in
     Array.iter
       (fun (u : Refine_term.unit_) ->
         match dv.(g.Refine_term.scc_of.(u.Refine_term.u_id)) with
         | Some c ->
           let cu = Refine_term.culprit_unit c in
           Hashtbl.replace Refine_term.last_divergence u.Refine_term.u_span
             { Refine_term.dv_text = Refine_term.culprit_text g u.Refine_term.u_id c;
               dv_through_marked =
                 (match c with
                  | Refine_term.Marked _ -> g.Refine_term.scc_of.(cu) <> g.Refine_term.scc_of.(u.Refine_term.u_id)
                  | _ -> false) }
         | None -> ())
       g.Refine_term.units;
     if has_total then report_cap_total errctx t certs fails dv ~total:in_total ~reported);
  (* Vocabulary warning: runs last so [registered_measures] (set at the top of
     this function) is already populated — otherwise a user `@[measure]`
     would look unrecognized and warn spuriously. *)
  March_refine.Prof.mark "termination finish";
  (* Reflection demand (2026-12-24).  A recursive function that only lacks a
     termination proof to be reflected ([Refine_reflect.termination_wanted])
     gets the metric search of [infer_metrics]: its first Int parameter, then
     the other candidates, each checked exactly as a written `@[decreases]`
     is, in a scratch walk of that function alone.  A cycle whose metric
     proves is recorded as [metric] here, and [check_module] then checks the
     module again with the certificate seeded, as it does for a written
     metric.  Each cycle is searched once per module. *)
  (let module RT = Refine_term in
   if Sys.getenv_opt "MARCH_REFLECT_INFER" <> Some "0" then begin
     let t = Lazy.force term in
     let g = t.RT.graph in
     let span_of u = g.RT.units.(u).RT.u_span in
     (* Only what a predicate or a proof can reach is searched: a function
        nothing reasons about gains nothing from an equation, and the stdlib
        comes with every program.  Roots: the calls inside refinement
        predicates of the program's own files, its lemmas, and every lemma it
        calls.  From a
        root, everything it calls and everything its own signature's
        predicates call (a predicate call belongs to the declaration that
        precedes it in its file). *)
     (* The program's own files: the entry file and everything that is not
        the stdlib.  Not [hidden], which depends on the flags of the run: the
        same program must reflect the same functions under every flag. *)
     let entry = m.A.mod_name.A.span.A.file in
     let visible (sp : A.span) = sp.A.file = entry || not (is_stdlib_source_file sp.A.file) in
     let needed =
       lazy
         (
         let n = Array.length g.RT.units in
         let by_file : (string, (int * int * int) list) Hashtbl.t = Hashtbl.create 64 in
         Array.iter
           (fun (u : RT.unit_) ->
             let sp = u.RT.u_span in
             Hashtbl.replace by_file sp.A.file
               ((sp.A.start_line, sp.A.start_col, u.RT.u_id)
                :: Option.value ~default:[] (Hashtbl.find_opt by_file sp.A.file)))
           g.RT.units;
         let sorted : (string, (int * int * int) array) Hashtbl.t = Hashtbl.create 64 in
         Hashtbl.iter (fun f l -> Hashtbl.replace sorted f (Array.of_list (List.sort compare l))) by_file;
         let owner_of (sp : A.span) : int option =
           match Hashtbl.find_opt sorted sp.A.file with
           | None -> None
           | Some a ->
             let key = (sp.A.start_line, sp.A.start_col, max_int) in
             let lo = ref 0 and hi = ref (Array.length a) in
             while !lo < !hi do
               let mid = (!lo + !hi) / 2 in
               if compare a.(mid) key <= 0 then lo := mid + 1 else hi := mid
             done;
             if !lo = 0 then None else (let _, _, id = a.(!lo - 1) in Some id)
         in
         let out = Array.make n [] in
         let add src = function
           | RT.S_unit v -> out.(src) <- v :: out.(src)
           (* An interface call is not followed.  An `impl` method is never
              reflected (R1), so nothing it calls is needed through it, and
              following `==` to every `Eq` impl of the stdlib would search
              loops the program has nothing to do with. *)
           | _ -> ()
         in
         let roots = ref [] in
         List.iter
           (fun (st : RT.site) ->
             add st.RT.s_src st.RT.s_target;
             (* A lemma the program calls, wherever the lemma is written. *)
             match st.RT.s_target with
             | RT.S_unit v when visible st.RT.s_span && List.mem "lemma" g.RT.units.(v).RT.u_attrs -> roots := v :: !roots
             | _ -> ())
           g.RT.sites;
         List.iter
           (fun (sp, tgt) ->
             Option.iter (fun o -> add o tgt) (owner_of sp);
             if visible sp then (match tgt with RT.S_unit v -> roots := v :: !roots | _ -> ()))
           g.RT.pred_sites;
         Array.iter
           (fun (u : RT.unit_) ->
             (* A stdlib lemma this run has to prove is a root too: every one
                when the manifest is being written, and the lemmas of a
                stdlib file edited since the manifest was written.  A lemma
                the manifest vouches for is not: a program that does not use
                it must not pay for it. *)
             let proved_here = Hashtbl.mem lemma_unvouched u.RT.u_span in
             if List.mem "lemma" u.RT.u_attrs && (visible u.RT.u_span || proved_here) then roots := u.RT.u_id :: !roots)
           g.RT.units;
         let needed = Array.make n false in
         let rec reach v =
           if not needed.(v) then begin
             needed.(v) <- true;
             List.iter reach out.(v)
           end
         in
         List.iter reach !roots;
          needed)
     in
     (* A recursive lemma this run walks and found invalid for want of a
        termination proof (L4) is searched too: an induction over an Int
        needs its metric as much as a function does. *)
     let lemma_wants u =
       let un = g.RT.units.(u) in
       List.mem "lemma" un.RT.u_attrs && RT.is_recursive g u
       && (visible un.RT.u_span || Hashtbl.mem lemma_unvouched un.RT.u_span)
       && (match hidden with Some h -> not (h un.RT.u_span.A.file) | None -> true)
       && (not (Hashtbl.mem lemma_valid un.RT.u_span))
       && (match t.RT.certs.(g.RT.scc_of.(u)) with
           | RT.Unproved r -> not (List.mem r [ "reference"; "non-positive"; "unresolved" ])
           | _ -> false)
     in
     let targets =
       List.filter
         (fun si ->
           let ms = g.RT.sccs.(si) in
           List.exists
             (fun u -> (Hashtbl.mem Refine_reflect.termination_wanted (span_of u) && (Lazy.force needed).(u)) || lemma_wants u)
             ms
           && List.for_all
                (fun u ->
                  g.RT.units.(u).RT.u_decreases = None
                  && (not (Hashtbl.mem reflect_searched (span_of u)))
                  && Hashtbl.find_opt RT.last_certs (span_of u) <> Some "metric")
                ms)
         (List.init (Array.length g.RT.sccs) Fun.id)
     in
     if targets <> [] then begin
       List.iter (fun si -> List.iter (fun u -> Hashtbl.replace reflect_searched (span_of u) ()) g.RT.sccs.(si)) targets;
       let search () = infer_metrics ~root ?type_map t defs m.A.mod_decls ~targets ~tried:(fun _ -> None) in
       let found =
         match !early_state with
         | Early_done n when n > 0 ->
           (* On the late route the pass after this one starts these two
              tables afresh, so the search leaves nothing in them.  Early
              certificates spare that pass: put them back.  The frontier
              reaches the hot-reload slot hashes
              ([Reflect_state.used_logic_hash_of_name]). *)
           let frontier = Hashtbl.copy Reflect_state.check_frontier and uses = Hashtbl.copy Obligation.uses_tbl in
           let found = search () in
           if List.exists (fun (_, (c, _, _)) -> c <> None) found then begin
             let needed = Lazy.force needed in
             let reached =
               Array.exists
                 (fun (u : RT.unit_) -> needed.(u.RT.u_id) && List.mem u.RT.u_span !early_spans)
                 g.RT.units
             in
             if reached then raise_notrace Early_certs_abandoned;
             if Sys.getenv_opt "MARCH_REFLECT_DEBUG" <> None then
               Printf.eprintf "reflect-early: kept (the search reaches no early certificate)\n%!";
             (* A found metric is a late certificate: the pass after this one
                starts both tables afresh, as on the late route. *)
             found
           end else begin
             let put_back tbl saved = Hashtbl.reset tbl; Hashtbl.iter (Hashtbl.replace tbl) saved in
             put_back Reflect_state.check_frontier frontier;
             put_back Obligation.uses_tbl uses;
             found
           end
         | _ -> search ()
       in
       List.iter
         (fun (si, (c, _, _)) ->
           if Sys.getenv_opt "MARCH_REFLECT_DEBUG" <> None then
             List.iter
               (fun u ->
                 Printf.eprintf "reflect-infer: %s: %s\n%!" g.RT.units.(u).RT.u_name
                   (match c with
                    | Some c -> (match List.assoc_opt u c with
                                 | Some es -> "decreases " ^ String.concat ", " (List.map Refine_scope.pred_str es)
                                 | None -> "?")
                    | None -> "no metric"))
               g.RT.sccs.(si);
           match c with
           | Some c ->
             if List.exists (fun u -> List.mem "lemma" g.RT.units.(u).RT.u_attrs) g.RT.sccs.(si) then reflect_rerun := true;
             List.iter
               (fun u ->
                 Hashtbl.replace RT.last_certs (span_of u) "metric";
                 Option.iter (Hashtbl.replace reflect_metrics (span_of u)) (List.assoc_opt u c))
               g.RT.sccs.(si)
           | None -> ())
         found
     end
   end);
  March_refine.Prof.mark "reflection metric search";
  warn_predicate_decls ~path:m.A.mod_name.A.txt errctx ~strict:(decls_declare_verified m.A.mod_decls) m.A.mod_decls;
  (* Coverage audit: runs last, only when asked, and touches neither [errctx]
     nor the obligation ledger; it is a read-only classification of every
     declared refinement occurrence against the registration state this
     function has just finished building (ADT/record sorts, and, if
     [measure_axioms] is set, [measure_preamble_sorts]). Placed after
     [warn_predicate_decls] rather than before it so the audit can never
     observe a partially-registered module, and before any caller-side
     inference probe (`--refine-suggest*`, [Precond_infer.attach_promoted_fixes])
     gets a chance to re-run [check_module] against a hypothesis and disturb
     global state a naive audit implementation might have relied on; this
     one does not touch the obligation ledger at all, but the placement is
     chosen to make that true by construction, not by accident.

     Calls [Refine_audit] directly: no cycle, because [Refine_audit] depends
     only on [Refine_post] and earlier links in this file's own [include]
     chain, never on [Refine_check] itself (see [Refine_encode.ty_has_refinement]'s
     own comment for why it moved there). [?audit] carries the caller's sink
     as an ordinary optional function argument, not a global mutable ref: a
     caller that wants the result passes [~audit:(fun result -> ...)] and
     receives the classified list exactly once, synchronously, from this
     call; a caller that omits it (every caller before this flag existed)
     pays nothing and nothing is ever computed.

     [?pre_desugar_decls], when given, is the SAME module's decl list before
     [Desugar.desugar_module] ran. [m.A.mod_decls] is always POST-desugar
     (every caller of [check_module] passes the desugared module), which
     hides two real gaps from [Refine_audit.sites]/[classify] entirely: a
     multi-head function's clause merge drops every declared parameter type
     before this function ever runs, and a default-argument function
     survives only under mangled arity-variant names no plain call can
     resolve to, so a refinement that lands on the survivor gets a false
     [Enforced] verdict (whole-plan review, findings 1 and 2). Without
     [?pre_desugar_decls] this function cannot see either: the omission is
     silent, not a warning, matching every other optional argument here.
     Every existing caller that does not supply it keeps today's exact
     behaviour ([desugar_dropped] simply has nothing to compare against). *)
  March_refine.Prof.mark "vocabulary warning, coverage";
  match audit with
  | None -> ()
  | Some sink ->
    let post_sites = Refine_audit.sites audit_decls in
    let dropped =
      match pre_desugar_decls with
      | None -> []
      | Some pre_decls -> Refine_audit.desugar_dropped ~pre:(Refine_audit.sites pre_decls) ~post:post_sites
    in
    let dropped_reason =
      "this refinement was declared here, but no occurrence with the same \
       enclosing name and predicate text survives desugaring: either the \
       declared type was discarded entirely (a multi-head function's \
       clause merge drops every parameter type before the checker ever \
       sees it) or it now lives only under a mangled name a plain call \
       cannot resolve to (a default-argument function's arity variant, \
       e.g. `f$2`). See specs/todos/2026-09-03-desugar-dropped-refinement-unchecked.md."
    in
    sink
      (List.map (fun s -> (s, Refine_audit.Unenforced dropped_reason)) dropped
      @ List.map (fun s -> (s, Refine_audit.classify s)) post_sites)

(* Reflection R2 for a metric certificate.  The encoder is built before the
   walk, and a metric certificate is decided after it, so a function whose
   only blocker was the missing certificate is left out of the logic.  When
   the walk certifies one, the module is checked again with that certificate
   known to the encoder ([Refine_reflect.seed_certs]). Drop diagnostics from
   superseded passes. A newly reflected helper can unlock another metric
   proof, so repeat while each pass adds a certificate. Each certificate
   was proved without the new function's equation. Only a module whose walk
   planned metrics (`@[decreases]`,
   `cap total`, the termination report) can need it, and never for an
   `@[opaque]` function, whose body stays out of the logic whatever its
   certificate: the stdlib is checked with every program, so one opaque
   stdlib function with a metric would otherwise check every program twice. *)
(* See [nonreflecting_spans], beside [early_metric_certs]. *)

(* ── Whole-pass skip ─────────────────────────────────────────────────────
   Most programs give this pass nothing to check: no refinement, proof,
   assertion or contract-related attribute of their own, and no call to a
   stdlib function whose signature carries one.  Under the same conditions
   as [?skip_stdlib_bodies] (no report or audit reads the ledger, a healthy
   z3, no hot reload), such a program's check can produce no diagnostic in
   the user's files: every phase before the final walk works over the
   stdlib, whose results only the walk reads, and the walk over the user's
   code finds no obligation.  [nothing_to_check] answers that question
   conservatively, by syntax and by bare name (a user call that merely
   shares a name with a contracted stdlib function keeps the pass on).  It
   returns the first reason the pass must run, or [None].
   See specs/progress/2026-12-05-refine-skip-when-nothing-to-check.md. *)
let rec ty_refined (t : A.ty) : bool =
  match t with
  | A.TyRefine _ -> true
  | A.TyCon (_, ts) | A.TyTuple ts -> List.exists ty_refined ts
  | A.TyArrow (a, b) | A.TyNatOp (_, a, b) -> ty_refined a || ty_refined b
  | A.TyRecord fs -> List.exists (fun (_, t) -> ty_refined t) fs
  | A.TyLinear (_, t) | A.TyScoped t | A.TyNeeds (t, _) -> ty_refined t
  | A.TyVar _ | A.TyNat _ | A.TyChan _ -> false

let opt_ty_refined = function Some t -> ty_refined t | None -> false

let param_refined (p : A.param) = opt_ty_refined p.A.param_ty

let bare_name (s : string) : string =
  match String.rindex_opt s '.' with Some i -> String.sub s (i + 1) (String.length s - i - 1) | None -> s

(* The attributes of [known_fn_attributes] this pass never reads (only
   [warn_unknown_attributes] does, which runs under the skip too).  Any other,
   an unknown one included, keeps the pass on. *)
let inert_fn_attributes =
  [ "deprecated"; "kernel"; "needs_var"; "net_dest"; "no_alloc"; "no_warn_race"; "no_warn_recursion"; "scoped_param";
    "stdlib_internal"; "vectorize" ]

let attr_name (a : string) = match String.index_opt a ':' with Some i -> String.sub a 0 i | None -> a

let nothing_to_check ~(is_user : string -> bool) (decls : A.decl list) : string option =
  (* The bare names a user program may not mention: every stdlib function,
     impl method, interface method, actor message, type, constructor and
     record field whose declaration carries a refinement, a proof attribute
     or a law. *)
  (* A user decl is one whose own span is in a user file; a stdlib decl's
     span is in a stdlib file. *)
  let decl_file = function
    | A.DFn (fd, _) -> Some fd.A.fn_name.A.span.A.file
    | A.DLet (_, _, sp) | A.DType (_, _, _, _, sp) | A.DActor (_, _, _, sp) | A.DProtocol (_, _, sp)
    | A.DMod (_, _, _, sp) | A.DSig (_, _, sp) | A.DInterface (_, sp) | A.DImpl (_, sp) | A.DExtern (_, sp)
    | A.DUse (_, sp) | A.DAlias (_, sp) | A.DNeeds (_, sp) | A.DProofCap (_, _, sp) | A.DOpts (_, sp)
    | A.DAlwaysLinearType (_, _, _, _, _, sp) | A.DTransitions (_, _, sp) | A.DApp (_, sp) | A.DDeriving (_, _, sp)
    | A.DSatisfy (_, _, sp) | A.DTest (_, sp) | A.DDescribe (_, _, sp) | A.DSetup (_, sp) | A.DSetupAll (_, sp) ->
      Some sp.A.file
  in
  (* A module or `describe` is never classified itself: its declarations are,
     one by one (a stdlib module's own span need not be in its file). *)
  let user_decl d = match decl_file d with Some f -> is_user f | None -> true in
  let contracted : (string, unit) Hashtbl.t = Hashtbl.create 256 in
  let add n = Hashtbl.replace contracted (bare_name n) () in
  (* A refined return alone is not a contract a caller must meet: at a call
     it is only an assumption, and a program with no obligation of its own
     has nothing to use it for.  A refined parameter is a precondition every
     call must discharge, and a proof attribute (a lemma, a measure, a
     reflected function) is read wherever the function is named. *)
  let params_refined (fd : A.fn_def) =
    List.exists
      (fun (c : A.fn_clause) ->
        List.exists (function A.FPNamed p | A.FPDefault (p, _) -> param_refined p | A.FPPat _ -> false) c.A.fc_params)
      fd.A.fn_clauses
  in
  let fn_contracted (fd : A.fn_def) =
    params_refined fd || List.exists (fun a -> not (List.mem (attr_name a) inert_fn_attributes)) fd.A.fn_attrs
  in
  let rec scan_std (ds : A.decl list) =
    List.iter
      (function
        | A.DFn (fd, _) -> if fn_contracted fd then add fd.A.fn_name.A.txt
        | A.DImpl (idf, _) ->
          List.iter (fun (n, fd) -> if fn_contracted fd then (add n.A.txt; add fd.A.fn_name.A.txt)) idf.A.impl_methods
        | A.DInterface (idf, _) ->
          (* An impl of an interface with a law or a refined method owes a
             proof: the user's `impl` names the interface. *)
          if idf.A.iface_laws <> [] || List.exists (fun (md : A.method_decl) -> ty_refined md.A.md_ty) idf.A.iface_methods
          then add idf.A.iface_name.A.txt;
          List.iter (fun (md : A.method_decl) -> if ty_refined md.A.md_ty then add md.A.md_name.A.txt) idf.A.iface_methods;
          List.iter (fun (fd : A.fn_def) -> add fd.A.fn_name.A.txt) idf.A.iface_laws
        | A.DActor (_, n, ad, _) ->
          let refined =
            ad.A.actor_invariant <> None
            || List.exists (fun (f : A.field) -> ty_refined f.A.fld_ty) ad.A.actor_state
            || List.exists param_refined ad.A.actor_init_params
          in
          if refined then add n.A.txt;
          List.iter
            (fun (h : A.actor_handler) ->
              if refined || h.A.ah_ensures <> None || List.exists param_refined h.A.ah_params then add h.A.ah_msg.A.txt)
            (A.actor_body_handlers ad)
        | A.DType (_, n, _, td, _) | A.DAlwaysLinearType (_, _, n, _, td, _) -> (
          match td with
          | A.TDAlias (t, vps) -> if ty_refined t || vps <> [] then add n.A.txt
          | A.TDVariant vs ->
            if List.exists (fun (v : A.variant) -> List.exists ty_refined v.A.var_args) vs then begin
              add n.A.txt;
              List.iter (fun (v : A.variant) -> add v.A.var_name.A.txt) vs
            end
          | A.TDRecord fs ->
            if List.exists (fun (f : A.field) -> ty_refined f.A.fld_ty) fs then begin
              add n.A.txt;
              List.iter (fun (f : A.field) -> add f.A.fld_name.A.txt) fs
            end)
        | A.DMod (_, _, inner, _) | A.DDescribe (_, inner, _) -> scan_std inner
        | _ -> ())
      (List.filter
         (function A.DMod _ | A.DDescribe _ -> true | d -> not (user_decl d))
         ds)
  in
  let reason = ref None in
  let fail why = if !reason = None then reason := Some why in
  let mention (n : string) = if Hashtbl.mem contracted (bare_name n) then fail ("mentions `" ^ n ^ "`") in
  let ty (t : A.ty) =
    if ty_refined t then fail "a refinement type";
    let rec names (t : A.ty) =
      match t with
      | A.TyCon (n, ts) -> mention n.A.txt; List.iter names ts
      | A.TyTuple ts -> List.iter names ts
      | A.TyArrow (a, b) | A.TyNatOp (_, a, b) -> names a; names b
      | A.TyRecord fs -> List.iter (fun ((f : A.name), t) -> mention f.A.txt; names t) fs
      | A.TyLinear (_, t) | A.TyScoped t | A.TyNeeds (t, _) | A.TyRefine (t, _, _) -> names t
      | A.TyVar _ | A.TyNat _ | A.TyChan _ -> ()
    in
    names t
  in
  let param (p : A.param) = Option.iter ty p.A.param_ty in
  let expr (e : A.expr) =
    Refine_encode.iter_all
      (fun e ->
        match e with
        | A.EVar n -> mention n.A.txt
        | A.ECon (n, _, _) -> mention n.A.txt
        | A.ERecord (fs, _) | A.ERecordUpdate (_, fs, _) -> List.iter (fun ((f : A.name), _) -> mention f.A.txt) fs
        | A.EField (_, f, _) -> mention f.A.txt
        | A.ELam (ps, _, _) -> List.iter param ps
        | A.ELet (b, _) -> Option.iter ty b.A.bind_ty
        | A.ELetFn (_, ps, rt, _, _) -> List.iter param ps; Option.iter ty rt
        | A.EAnnot (_, t, _) -> ty t
        | A.EProof _ -> fail "a proof"
        | A.EAssert _ -> fail "an assert"
        | A.ERefineMsg _ -> fail "a refinement message"
        | _ -> ())
      e
  in
  let fn (fd : A.fn_def) =
    List.iter
      (fun a ->
        let name = attr_name a in
        if not (List.mem name inert_fn_attributes) then
          fail (Printf.sprintf "`@[%s]` on `%s`" name fd.A.fn_name.A.txt))
      fd.A.fn_attrs;
    Option.iter ty fd.A.fn_ret_ty;
    List.iter
      (fun (c : A.fn_clause) ->
        List.iter
          (function A.FPNamed p -> param p | A.FPDefault (p, d) -> param p; expr d | A.FPPat _ -> ())
          c.A.fc_params;
        Option.iter expr c.A.fc_guard;
        expr c.A.fc_body)
      fd.A.fn_clauses
  in
  let rec scan_user (ds : A.decl list) =
    List.iter
      (fun d ->
        if !reason = None then
          match d with
          | A.DMod (_, _, inner, _) | A.DDescribe (_, inner, _) -> scan_user inner
          | d when not (user_decl d) -> ()
          | A.DFn (fd, _) -> fn fd
          | A.DLet (_, b, _) -> Option.iter ty b.A.bind_ty; expr b.A.bind_expr
          | A.DType (_, _, _, td, _) | A.DAlwaysLinearType (_, _, _, _, td, _) -> (
            match td with
            | A.TDAlias (t, vps) -> ty t; if vps <> [] then fail "a value-indexed alias"
            | A.TDVariant vs -> List.iter (fun (v : A.variant) -> List.iter ty v.A.var_args) vs
            | A.TDRecord fs -> List.iter (fun (f : A.field) -> ty f.A.fld_ty) fs)
          | A.DActor (_, _, ad, _) ->
            if ad.A.actor_invariant <> None then fail "an actor invariant";
            List.iter (fun (f : A.field) -> ty f.A.fld_ty) ad.A.actor_state;
            List.iter param ad.A.actor_init_params;
            expr ad.A.actor_init;
            List.iter
              (fun (h : A.actor_handler) ->
                if h.A.ah_ensures <> None then fail "a handler `ensures`";
                List.iter param h.A.ah_params;
                expr h.A.ah_body)
              (A.actor_body_handlers ad);
            Option.iter (fun (h : A.actor_handler) -> expr h.A.ah_body) ad.A.actor_on_stop
          | A.DImpl (idf, _) ->
            mention idf.A.impl_iface.A.txt;
            List.iter (fun (_, fd) -> fn fd) idf.A.impl_methods
          | A.DInterface (idf, _) ->
            if idf.A.iface_laws <> [] then fail "an interface law";
            List.iter
              (fun (md : A.method_decl) -> ty md.A.md_ty; Option.iter expr md.A.md_default)
              idf.A.iface_methods
          | A.DApp (app, _) ->
            expr app.A.app_body;
            Option.iter expr app.A.app_on_start;
            Option.iter expr app.A.app_on_stop
          | A.DTest (t, _) -> expr t.A.test_body
          | A.DSetup (e, _) | A.DSetupAll (e, _) -> expr e
          | A.DOpts _ -> fail "a `cap` declaration"
          | A.DProofCap _ -> fail "a proof capability"
          | A.DSig (_, sd, _) -> List.iter (fun (_, t) -> ty t) sd.A.sig_fns
          | A.DExtern (ed, _) ->
            List.iter
              (fun (ef : A.extern_fn) -> ty ef.A.ef_ret_ty; List.iter (fun (_, t) -> ty t) ef.A.ef_params)
              ed.A.ext_fns
          (* The ones the final walk does not walk either ([walk_final]'s "not
             walked" list): no annotation or expression a predicate can be in. *)
          | A.DProtocol _ | A.DTransitions _ | A.DDeriving _ | A.DSatisfy _ | A.DUse _ | A.DAlias _ | A.DNeeds _ -> ())
      ds
  in
  scan_std decls;
  scan_user decls;
  !reason

let check_module ?root ?measure_axioms ?stdlib_files ?audit ?pre_desugar_decls ?type_map ?reflect_certs ?skip_stdlib_bodies
    (errctx : Err.ctx) (m : A.module_) : unit =
  Option.iter (fun out -> out := None) reflect_certs;
  Hashtbl.reset Refine_reflect.seed_certs;
  Hashtbl.reset reflect_searched;
  Hashtbl.reset reflect_metrics;
  reflect_rerun := false;
  early_state := Early_untried;
  early_spans := [];
  (* The whole-pass skip needs every condition the stdlib-body skip does
     ([final_hidden]; the driver decides the rest: no report, audit or debug
     switch reads what the walk produced, z3 is healthy, no hot reload);
     [MARCH_REFINE_SKIP=0] turns it off (an A/B switch for the gate, not a
     user setting). *)
  let nothing_to_check =
    match final_hidden ~audit skip_stdlib_bodies with
    | Some _ when Sys.getenv_opt "MARCH_REFINE_SKIP" = Some "force" ->
      (* scripts/refine-skip-gate.sh --self-test only: skip whatever the
         program says, so the gate can show it sees the difference. *)
      true
    | Some hidden when Sys.getenv_opt "MARCH_REFINE_SKIP" <> Some "0" ->
      let why = nothing_to_check ~is_user:(fun f -> not (hidden f)) m.A.mod_decls in
      (match Sys.getenv_opt "MARCH_REFINE_SKIP_DEBUG", why with
       | Some _, Some w -> Printf.eprintf "refine-skip: off (%s)\n%!" w
       | Some _, None -> Printf.eprintf "refine-skip: on\n%!"
       | None, _ -> ());
      why = None
    | _ -> false
  in
  let saved_shared = !Refine.shared_files in
  Refine.shared_files := final_hidden ~audit skip_stdlib_bodies;
  Fun.protect ~finally:(fun () -> Refine.shared_files := saved_shared; March_refine.Prof.report ()) @@ fun () ->
  let before = errctx.Err.diagnostics in
  (* Every pass after the first reads the first one's [pass_memo]. *)
  let memo = ref None in
  let nonreflecting = lazy (nonreflecting_spans [] m.A.mod_decls) in
  let rec check () =
    match pass () with
    | () -> after_pass ()
    | exception Early_certs_abandoned ->
      if Sys.getenv_opt "MARCH_REFLECT_DEBUG" <> None then
        Printf.eprintf "reflect-early: abandoned (a metric search succeeded)\n%!";
      early_state := Early_off;
      early_spans := [];
      Hashtbl.reset Refine_reflect.seed_certs;
      Hashtbl.reset reflect_searched;
      Hashtbl.reset reflect_metrics;
      reflect_rerun := false;
      errctx.Err.diagnostics <- before;
      check ()
  and pass () =
    (try check_module_pass ?root ?measure_axioms ?stdlib_files ?audit ?pre_desugar_decls ?type_map
           ?reflect_certs ?skip_stdlib_bodies ~nothing_to_check ~memo errctx m
     with Nothing_to_check -> ())
  and after_pass () =
    let late =
      Hashtbl.fold
        (fun sp c acc ->
          match Hashtbl.find_opt Refine_reflect.encoder_blocked sp with
          | Some txt when c = "metric" && String.starts_with ~prefix:"R2:" txt
                          && not (Hashtbl.mem Refine_reflect.seed_certs sp || List.mem sp (Lazy.force nonreflecting)) ->
            (sp, c) :: acc
          | _ -> acc)
        Refine_term.last_certs []
    in
    let rerun = !reflect_rerun in
    reflect_rerun := false;
    if late <> [] || rerun then begin
      if Sys.getenv_opt "MARCH_REFLECT_DEBUG" <> None then
        List.iter
          (fun ((sp : A.span), _) ->
            Printf.eprintf "reflect-recheck: %s:%d: a late metric certificate re-runs the whole check\n%!"
              sp.A.file sp.A.start_line)
          late;
      List.iter (fun (sp, c) -> Hashtbl.replace Refine_reflect.seed_certs sp c) late;
      errctx.Err.diagnostics <- before;
      check ()
    end
  in
  Fun.protect ~finally:(fun () -> Hashtbl.reset Refine_reflect.seed_certs) check
