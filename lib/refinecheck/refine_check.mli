(** Refinement checking — the post-typecheck pass that discharges refinement
    obligations through the Z3 bridge.

    {1 What this interface is}

    The implementation has {b 198} top-level values. Seventeen of them have a
    caller outside this module; the rest are the checker's internals and are
    now hidden. See the module docstring and the §-numbered table of contents
    in [refine_check.ml] for the internal structure.

    Everything here was kept because a sweep of [bin/ lib/ lsp/ forge/ test/
    js/] found it referenced from outside — qualified ([Refine_check.x]) or
    through the [RC.]/[Rc.] aliases in [precond_infer], [postcond_infer] and
    [bin/main.ml]. Mentions inside doc comments were discarded by hand. If you
    need something that is not here, expose it deliberately rather than
    reaching around the interface.

    {1 The one entry point}

    [check_module] is what the driver calls: 52 of the qualified references in
    the tree are to it. Everything else exists because two later passes
    ([precond_infer], [postcond_infer], [division_safety]) and the migration
    checker re-use pieces of the machinery it sets up — several of them
    {i require} [check_module] to have run first, because the registration
    globals they read are populated by it. *)

module A = March_ast.Ast
module Smt = March_refine.Smt
module Err = March_errors.Errors

(** {1 Types crossing the boundary} *)

(** A refined parameter: position, predicate binder, predicate expression, and
    the SMT sort of its base type when that base is not [Int] (a [String], a
    registered ADT, or a 1-constructor record; [None] for plain [Int]). *)
type rparam = {
  idx : int;
  binder : string;
  pred : A.expr;
  sort : string option;
}

(** How a return refinement's predicate relates to the callee's parameters:
    [Closed] mentions only the binder and is usable as-is; [Relational] also
    mentions the named parameters and needs their actuals substituted;
    [Unusable] cannot be reflected. *)
type pred_scope = Closed | Relational of string list | Unusable

(** A function's refinement-relevant signature: parameter names, which of them
    are strings, their scalar SMT sorts, the refined ones, and the return
    refinement with its sort. *)
type fn_sig = {
  param_names : string list;
  param_str : bool list;
  param_scalar : Smt.sort list;
  param_tys : A.ty option list;
  refined : rparam list;
  ret : (string * A.expr) option;
  ret_sort : string option;
  ret_ty : A.ty option;
}

(** Resolution context for a call: the current module path, its aliases, its
    [use] selectors, and the locally bound names that shadow them. *)
type rctx = {
  modpath : string;
  aliases : (string * string) list;
  uses : (string * A.use_selector * string) list;
  locals : string list;
  binds : (string * A.span) list;
  actor_facts : (A.span, A.expr list) Hashtbl.t option;
}

(** The empty context — module path [""], nothing aliased, used or shadowed. *)
val rctx0 : rctx

(** {1 Entry point} *)

(** Reflection demand: the recursive functions the last [check_module]
    certified by searching for a termination metric, because a proof was the
    only thing keeping them out of the logic, with the metric that proved.
    Keyed by the declaring name's span. *)
val reflect_metrics : (March_ast.Ast.span, March_ast.Ast.expr list) Hashtbl.t

(** Check one module: register its types and measures, walk every declaration,
    and report violated preconditions, postconditions and division-safety
    obligations through the error context.

    [?root] is the project root handed to the SMT bridge (default
    [Sys.getcwd ()]). [?measure_axioms] enables the measure-axiom preamble
    (default [true]). [?stdlib_files] names the files that ARE the standard
    library, which decides whether a competing [List.length] is the stdlib's
    own; omitting it is safe (the answer becomes "no file is") but disables
    nothing. [?audit], if given, is called exactly once, synchronously,
    after every registration step this function performs (ADT/record sorts,
    and, when [~measure_axioms] is set, the measure preamble) and after the
    vocabulary warning, with the coverage-audit classification of every
    declared refinement occurrence in [m] ([Refine_audit.sites] run through
    [Refine_audit.classify]). Omitting it (the default) computes nothing:
    neither [Refine_audit.sites] nor [Refine_audit.classify] runs at all. No
    global state is involved; the sink is an ordinary optional argument,
    called once per [check_module] invocation, and never stored.

    [?pre_desugar_decls], when given, is [m]'s OWN decl list as it was
    before [Desugar.desugar_module] ran over it -- not the stdlib-prepended,
    post-desugar [m.A.mod_decls] this function otherwise only ever sees.
    Used only together with [?audit]: every site in the pre-desugar list
    with no occurrence of the same declaration name and predicate text in
    the post-desugar list ([Refine_audit.desugar_dropped]) is reported
    [Unenforced], overriding whatever [Refine_audit.classify] would say
    about the nearest post-desugar decl (which may not exist at all, or may
    be a desugar-synthesized name a plain call cannot resolve to). Omitting
    it keeps every existing caller's behaviour identical: a multi-head
    function's dropped parameter refinement stays invisible to the audit,
    and a default-argument function's parameter still reports a possibly
    false [Enforced], exactly as before this parameter existed.

    [?reflect_certs] receives the termination certificates for the reflection
    report when the module walk can decide them. A [None] result asks the
    caller to run the report's scratch check with every metric demanded.

    [?skip_stdlib_bodies], when given, names the files whose diagnostics the
    caller never shows (the stdlib's, the entry file excluded).  The final
    walk then leaves out the bodies wholly inside those files, where that
    cannot change anything a later walk sees ([walk_final] in the
    implementation says exactly where).  Ignored under [?audit],
    [Refine_term.check_all], [Refine_term.infer] and
    [Refine_term.infer_demand].  The caller must not pass it when anything
    reads what the stdlib walk itself produced (the obligation ledger, the
    reflection frontier, hot-reload logic hashes, ...); bin/main.ml's
    [refine_skip_stdlib_bodies] is that list.  Omitted (every caller but the
    driver's compile path), the walk is unchanged.

    Under the same conditions, a program that gives the pass nothing to check
    ([nothing_to_check] answers [None]) skips it whole: only the module
    registration and the unknown-attribute warning run.
    [MARCH_REFINE_SKIP=0] turns that off; scripts/refine-skip-gate.sh pins
    that it prints nothing different. *)
val check_module :
  ?root:string ->
  ?measure_axioms:bool ->
  ?stdlib_files:string list ->
  ?audit:((Refine_audit.site * Refine_audit.disposition) list -> unit) ->
  ?pre_desugar_decls:A.decl list ->
  ?type_map:(A.span, March_typecheck.Typecheck.ty) Hashtbl.t ->
  ?reflect_certs:(A.span, string) Hashtbl.t option ref ->
  ?skip_stdlib_bodies:(string -> bool) ->
  Err.ctx ->
  A.module_ ->
  unit

(** {1 Signature extraction and resolution}

    Used by [precond_infer] / [postcond_infer] to answer "what would the
    checker make of this function?" without paying for a full
    [check_module]. *)

(** The refinement signature of a function definition. *)
val sig_of_fn : A.fn_def -> fn_sig

(** Every definition in a declaration list, by name; [None] where a name is
    defined more than once ambiguously. *)
val collect_all_defs : A.decl list -> (string, fn_sig option) Hashtbl.t

(** Memoised abstract-refinement names per function key (from
    [Refine_param.fn_defs_tbl]).  Exposed so inference-lite can withdraw a
    key while it probes a hypothesised signature. *)
val abstracts_tbl : (string, string list) Hashtbl.t

(** One run of the element-return gate over [decls] (fixpoint rounds): every
    function whose declared element return the checker proves is added to
    [Refine_param.elem_ret_proved].  Exposed for inference-lite's TRUE test
    (design 2026-10-20 §2, K4); the caller owns saving/restoring that table. *)
val gate_elem_returns : root:string -> (string, fn_sig option) Hashtbl.t -> March_ast.Ast.decl list -> unit

(** The signature a refined function-typed {i parameter} presents to calls made
    through it, or [None] when it has none. *)
val entry_of_sig : fn_sig -> fn_sig option

(** How a predicate relates to a parameter list — see {!pred_scope}. *)
val classify_pred : string -> string list -> A.expr -> pred_scope

(** Whether a name is one of the operators a refinement predicate may apply. *)
val known_predicate_fn : string -> bool

(** The [impl] methods whose contracts [collect_all_defs] can adopt
    unambiguously. *)
val adoptable_impl_methods : A.decl list -> string list

(** The same function with every parameter refinement erased — used where a
    contract must not be assumed because no caller was obliged to establish
    it. *)
val strip_param_refinements : A.fn_def -> A.fn_def

(** {1 Shadowing helpers}

    Exposed for [division_safety], which threads the same fact channels: a
    name rebound in between must retire from every channel, or a stale fact
    proves a goal about a different value. *)

(** Retire path facts mentioning any of the given rebound names. *)
val path_shadow : (A.expr * bool) list -> string list -> (A.expr * bool) list

(** Every name a pattern binds. *)
val pat_binders : A.pattern -> string list

(** {1 Traversal and postconditions}

    These require [check_module]'s registration globals to be populated, i.e.
    they are not standalone entry points. *)

(** Walk a declaration list, checking every call site in it. *)
val visit_decls :
  root:string ->
  Err.ctx ->
  (string, fn_sig option) Hashtbl.t ->
  rctx ->
  A.decl list ->
  unit

(** Call sites the last walk PROMOTED to a demonstrated precondition failure:
    the span the warning was reported at, the enclosing function's qualified
    name, and its [fn_def]. Most recent first; [check_module] clears it.

    Exposed for [Precond_infer.attach_promoted_fixes], which drains it AFTER
    the walk to attach the precondition each site should declare. It is
    deliberately not drained during the walk — see the ref's own comment in
    [Refine_call]. *)
val promoted_sites : (A.span * string * A.fn_def) list ref

(** Source files the caller declared to be the stdlib's, as handed to
    [check_module ~stdlib_files]. The one notion of "not the user's code" the
    pass has; exposed so a post-pass reuses it rather than inventing a second. *)
val stdlib_source_files : string list ref

(** Check one function's postcondition and report it. *)
val check_fn_post : root:string -> Err.ctx -> A.fn_def -> unit

(** The same check as a verdict. [?emit:false] answers "would this
    postcondition verify?" without emitting a diagnostic or double-counting
    the obligation. *)
val check_fn_post_verdict :
  root:string -> Err.ctx -> ?emit:bool -> A.fn_def -> bool

(** [check_fn_post_verdict ~emit:false] with every other contract in the
    (already gated) table lent to the function's tail calls, and none of its
    own: the inference oracle's TRUE test for a return. *)
val post_holds_lent :
  root:string -> Err.ctx -> defs:(string, fn_sig option) Hashtbl.t -> qualified:string -> A.fn_def -> bool

(** Drop the postconditions that did not verify, so no later obligation may
    rest on an unproven premise. *)
val gate_unverified_posts :
  root:string ->
  Err.ctx ->
  (string, fn_sig option) Hashtbl.t ->
  A.decl list ->
  unit

(** {1 Priming the type tables}

    Called by [--check-migration], which runs [check_fn_post] against a
    synthesised signature and so must register the sorts itself. *)

val register_adt_names : ?path:string -> A.decl list -> unit
val register_field_sorts : A.decl list -> unit

(** {1 The inert-signature warning's own condition}

    True iff [t] carries a refinement ANYWHERE the warning machinery looks --
    a [TyCon] argument, either side of a [TyArrow], a [TyTuple] element, a
    [TyRecord] field, or a [TyLinear] wrapper. This is exactly the condition
    [warn_sig_fn_refinement] / [warn_extern_fn_refinement] /
    [warn_iface_method_refinement] gate on before firing (see
    [warn_predicate_decls]'s `sig_fns` / `extern_fn` / `md_ty` arms).  Exposed
    so [Refine_audit.classify] can DERIVE its [Inert_warned] verdict from the
    warning's own condition rather than assert the correspondence -- see Task
    2's review, finding 2: narrowing this function's recursion silently
    breaks the correspondence while leaving every other test green. *)
val ty_has_refinement : A.ty -> bool

(** {1 Element entries}

    A container's element facts (multi-arg design 2026-10-18 §2.2, R1): one
    slot per type parameter, plus relations between scalar slots.  Exposed
    for [test_refinecheck]'s [element-entries] group, which unit-tests the
    normal form on hand-built entries (phase 1a builds no relation, so no
    program reaches it yet). *)

type elem =
  | Refined of (string * A.expr * string option)
  | Container of entry

and entry = { cont : string; slots : elem option list; rels : rel list }

and rel = { rel_args : (int * string * string option) list; rel_pred : A.expr }

(** (I1)-(I3): a one-slot relation is conjoined into its slot (the slot's
    fact first), a [true] relation drops, a relation over a nested-container
    slot drops, relation sort markers follow the slot's.  The identity on an
    entry without relations. *)
val normalize_entry : entry -> entry

(** The conjunction of two facts about one container: slots pairwise, the
    first argument's (incoming) fact first; relations concatenated;
    normalised.  Entries that do not line up keep the first. *)
val entry_meet : entry -> entry -> entry

(** {1 Not API — declared only because they are dead}

    These three have no caller anywhere: not in this module, not outside it.
    Hiding them would make each an [unused-value-declaration] error under
    warnings-as-errors, so they are declared here with this note instead. They
    are candidates for deletion, not for use.

    [register_types_for_check] is the interesting one: its own docstring says
    [--check-migration] calls it, and [--check-migration] does not — it calls
    {!register_adt_names} and {!register_field_sorts} directly (see
    [bin/main.ml]'s [Rc] block), so the table-clearing that only this function
    does never happens. That is a behavioural question, not an interface one;
    it is recorded in this phase's progress note rather than changed here. *)

val smt_sort_of_marker : string option -> Smt.sort
val register_types_for_check : A.decl list -> unit
val expr_binds_name : string -> A.expr -> bool

(** The last checked module's lemmas, for the LSP key (reflection §7.2,
    phase 2): (declaring file, qualified name, digest of the theorem and
    body, admitted). *)
val lemma_rows : (string * string * string * bool) list ref

(** The lemmas (file, qualified name) some call in the last module reaches. *)
val lemma_called : (string * string) list ref

(** Set by `--emit-lemma-manifest`: admit no stdlib lemma from
    `stdlib/lemmas.verified`; prove them all. *)
val manifest_off : bool ref

(** The stdlib lemmas the last module admitted, as (qualified name, manifest
    digest). *)
val manifest_rows : (string * string) list ref

(** The last checked module's valid lemmas (no L1-L5 error): qualified name,
    definition, admitted.  Read by [Lemma_test] and lemma-call inference. *)
val lemma_defs : (string * A.fn_def * bool) list ref

(** The lemma calls whose fact the last check added, by call span.  Lemma-call
    inference reads it to know an inserted call gave its fact. *)
val lemma_fact_spans : (A.span, unit) Hashtbl.t

(** L1: a lemma's declared result is [{Unit | P}] with [P] not mentioning the
    unit value; [Ok (binder, P)], or [Error why]. *)
val lemma_post : A.fn_def -> (string * A.expr, string) result

(** Why [check_module] must run the whole pass on a program, or [None] when
    the program gives it nothing to check: no refinement type, proof,
    assertion, `cap` declaration or proof attribute in a declaration whose
    file [is_user] accepts, and no mention, by bare name, of a function,
    method, message, type, constructor or field the other declarations give a
    precondition, a proof attribute or a law.  Syntactic and conservative. *)
val nothing_to_check : is_user:(string -> bool) -> A.decl list -> string option

(** How many decls the last [check_module]'s final walk left out under
    [?skip_stdlib_bodies] (0 without it).  For the test that pins that the
    skip engages. *)
val skipped_bodies : int ref

(** Passes [check_module] ran and termination graphs it built
    ([Refine_term.analyze]) since the process started.  A late metric
    certificate makes [check_module] run its pass twice; the second pass uses
    the first one's prepared module, termination graph and witness
    environment again, so it builds none ([MARCH_REFINE_PASS_MEMO=0] turns
    that off).  Tests observe both. *)
val passes_run : int ref

val term_builds : int ref

(** Functions whose metric certificate was decided before the encoder was built,
    since the process started (tests observe which route a certificate took). *)
val early_certified : int ref
