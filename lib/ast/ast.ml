(** March AST — the core abstract syntax tree.

    Every node carries a [span] for error reporting provenance.
    This is a foundational design decision: source location metadata
    is attached from day one so error messages always have context. *)

type span = {
  file : string;
  start_line : int;
  start_col : int;
  end_line : int;
  end_col : int;
}

(* Lower recognises a derived impl by [impl_iface.span.file = "<none>"]
   (lib/tir/lower.ml, [Mono.derived_impl_syms]), so a hand-written impl built
   with this span would be treated as derived (structural [==]). *)
let dummy_span =
  { file = "<none>"; start_line = 0; start_col = 0; end_line = 0; end_col = 0 }

(* The synthesized flat_map reference, callback and callback parameter have
   distinct inferred types. Keep the source location of this particular let*
   while reserving negative end columns outside the parser's span space. *)
let let_star_spans sp =
  let key tag = { sp with end_col = -((3 * sp.end_col) + tag) } in
  key 1, key 2, key 3

type name = { txt : string; span : span }

(** Linearity qualifiers for the linear/affine type system. *)
type linearity =
  | Unrestricted  (** Normal value, can be used any number of times *)
  | Linear        (** Must be used exactly once *)
  | Affine        (** Must be used at most once *)
  | Ghost         (** Proof-only (`ghost x : T`, `ghost let`): used only by
                      refinements, lemmas and other ghost code, and erased
                      before the program runs ([March_desugar.Ghost]).  Never
                      the qualifier of a type ([TyLinear]). *)

(** The capture variables a function's clause lists (`needs c`, ocap phase
    8c), recorded by the parser as attributes "needs_var:<name>". *)
let needs_vars_of_attrs (attrs : string list) : string list =
  let pre = "needs_var:" in
  let n = String.length pre in
  List.filter_map
    (fun a -> if String.length a > n && String.sub a 0 n = pre then Some (String.sub a n (String.length a - n)) else None)
    attrs

(** The 0-based indices of a function's parameters whose callback type has a
    `scoped` parameter, from the attributes desugar writes ("scoped_param:<i>"). *)
let scoped_params_of_attrs (attrs : string list) : int list =
  let pre = "scoped_param:" in
  let n = String.length pre in
  List.filter_map
    (fun a ->
      if String.length a > n && String.sub a 0 n = pre then int_of_string_opt (String.sub a n (String.length a - n))
      else None)
    attrs

(** Visibility qualifiers for module system. *)
type visibility =
  | Private       (** Only visible within the defining module (default) *)
  | Public        (** Exported from the module *)

(** Literals. *)
type literal =
  | LitInt of int
  | LitFloat of float
  | LitString of string
  | LitBool of bool
  | LitAtom of string                (** Atom literal: :ok, :error *)

(** Patterns for match expressions and let bindings. *)
type pattern =
  | PatWild of span                   (** Wildcard: _ *)
  | PatVar of name                    (** Variable binding *)
  | PatCon of name * pattern list     (** Constructor pattern: Some(x) *)
  | PatAtom of string * pattern list * span  (** Atom pattern: :ok(x), :error *)
  | PatTuple of pattern list * span   (** Tuple pattern: (a, b) *)
  | PatLit of literal * span          (** Literal pattern *)
  | PatRecord of (name * pattern) list * span (** Record pattern: { x, y = p } *)
  | PatAs of pattern * name * span    (** As pattern: pat as name *)
  | PatOr of pattern list * span      (** Or pattern: p1 | p2 | p3 *)

(** Expressions — the heart of the language. *)
type expr =
  | ELit of literal * span
  | EVar of name
  | EApp of expr * expr list * span        (** Function application: f(x, y) *)
  | ECon of name * expr list * span        (** Constructor application: Some(42) *)
  | ELam of param list * expr * span       (** Lambda: fn x -> x + 1 *)
  | EBlock of expr list * span             (** do ... end block *)
  | ELet of binding * span                 (** let x = expr (block-scoped) *)
  | EMatch of expr * branch list * span    (** match expr with | ... end *)
  | ETuple of expr list * span             (** Tuple construction *)
  | ERecord of (name * expr) list * span   (** Record literal: { x = 1, y = 2 } *)
  | ERecordUpdate of expr * (name * expr) list * span
      (** Record update: { state with count = state.count + 1 } *)
  | EField of expr * name * span           (** Field access: x.name *)
  | EIf of expr * expr * expr * span       (** if/do/else/end *)
  | ERestrict of expr list * expr * span
      (** [restrict e1, ..., en do body end]: entries, body, span of the whole
          (the [restrict] keyword's start is the span start). Each entry is an
          ordinary expression; [()] is the empty scope. *)
  | EMock of expr list * expr * expr * span
      (** [mock e1, ..., en with h do body end] (ocap phase 7; test builds
          only): scope entries, handler, body, span of the whole (the [mock]
          keyword's start is the span start). Inside [body], an interceptable
          operation the entries cover goes to the handler record [h]. *)
  | ECond of (expr * expr) list * span     (** match do cond_arm* end — boolean chain *)
  | EPipe of expr * expr * span            (** x |> f *)
  | EAnnot of expr * ty * span             (** Type annotation *)
  | EHole of name option * span            (** Typed hole: ?name or ? *)
  | EAtom of string * expr list * span     (** Atom expression: :ok(x), :error *)
  | ESend of expr * expr * span            (** send(cap, msg) *)
  | ESpawn of expr * span                  (** spawn(Actor) / spawn(Actor, a, b): the
                                               inner expr is [ECon (Actor, init_args, _)];
                                               the ctor's args are the actor's `init`
                                               arguments (D24), NOT a variant payload *)
  | EResultRef of int option               (** REPL magic: v or v(N) — last/Nth result *)
  | EDbg of expr option * span
      (** Debugger: dbg() pauses unconditionally; dbg(bool_expr) pauses when true;
          dbg(val_expr) logs the value and returns it. *)
  | ELetFn of name * param list * ty option * expr * span
      (** Local named recursive function: fn go(params) : ret_ty do body end *)
  | ELetQ of pattern * expr * expr * span
      (** Result-propagating binding: [let? p = e1; e2].
          The third field is the continuation (everything after the binding);
          [fold_letq] in the parser nests continuations at parse time. *)
  | ELetStar of pattern * expr * expr * span
      (** Generalized monadic-bind sugar: [let* p = e1; e2] desugars to
          [M.flat_map(e1, fn p -> e2 end)], where [M] is the head type
          constructor of [e1]'s inferred type (e.g. [Option], [Result],
          [List]) -- resolved by convention: [M]'s `flat_map` is looked up
          in the module of the SAME name as [M]. Unlike [ELetQ], not
          hardwired to any one type. The third field is the continuation;
          [fold_letq] in the parser nests continuations for both [ELetQ]
          and [ELetStar] at parse time. See
          specs/lang/let-star-generalized-bind.md. *)
  | EAssert of expr * span
      (** Test assertion: assert expr.
          When the inner expr is a binary comparison (==, !=, <, >, <=, >=),
          the eval pass evaluates both sides separately for rich error messages. *)
  | ESigil of string * expr * span
      (** Sigil expression: ~H"...", ~xml"...", ~toml"...", etc.
          The string is the sigil name (e.g. "H", "xml", "toml").
          The expr is the string content (may include interpolation).
          Desugared to Sigil.x(content) call by the desugar pass. *)
  | EProof of proof * span
      (** A ghost proof statement (proof hints: todos 2026-11-06-proof-assert-by,
          -proof-reveal-and-local-fuel, -proof-calc-blocks).  The refinement
          checker uses it; [Lemma_erase] removes it (keeping a [PWithFuel]
          body) before anything lowers, interprets or JIT-compiles. *)
  | ERefineMsg of expr * string * span
      (** A conjunct of a refinement predicate with an author-written message:
          `{Int | _ >= 0 else "index must not be negative" && ...}`.  Only
          the parser builds it, and only at a top-level `&&` conjunct of a
          [TyRefine] predicate.  The refinement checker strips it on entry
          ([Refine_msg.strip]) and keeps the message for its diagnostics, so
          no predicate reasoning ever sees this node. *)

and proof =
  | PAssertBy of expr * expr list
      (** `assert P by do hints end` / `assert P by hint(…)`: [P] proved with the
          hints' facts in scope, then assumed; the hints' facts do not leak. *)
  | PExistsBy of expr * expr
      (** A bounded existential assertion with a particular witness. *)
  | PReveal of expr
      (** `reveal f`: an [@[opaque]] function's definition is usable by the
          obligations after it in the enclosing block. *)
  | PWithFuel of expr * int * expr list
      (** `with fuel(f, N) do body end`: [f]'s unfolding depth is [N] for the
          obligations in [body].  The body is ordinary code and is kept. *)
  | PCalc of expr * calc_step list
      (** `calc do e0  op1 e1 by h1  op2 e2 … end`: each step is its own
          obligation; the chain's conclusion is assumed afterwards. *)

and calc_step = {
  cs_op : string;          (** "==", "<", "<=", ">", ">=" *)
  cs_rhs : expr;
  cs_hint : expr list;     (** the step's hint statements; [] for none *)
  cs_span : span;          (** the step's operator through its operand *)
}

and param = {
  param_name : name;
  param_ty : ty option;
  param_lin : linearity;
}

and binding = {
  bind_pat : pattern;
  bind_ty : ty option;      (** Optional type annotation *)
  bind_lin : linearity;
  bind_expr : expr;
}

and branch = {
  branch_pat : pattern;
  branch_guard : expr option;
  branch_body : expr;
}

(** Type expressions as written by the user (surface syntax).
    In the same recursive group as [expr] so that [TyRefine] can carry a
    predicate expression. *)
and ty =
  | TyCon of name * ty list          (** Type constructor: List(Int) *)
  | TyVar of name                    (** Type variable: a *)
  | TyArrow of ty * ty               (** Function type: a -> b *)
  | TyTuple of ty list               (** Tuple type: (a, b, c) *)
  | TyRecord of (name * ty) list     (** Record type: { x : Int, y : Float } *)
  | TyLinear of linearity * ty       (** Linearity-annotated type *)
  | TyScoped of ty
    (** [scoped T], the parameter of a callback type in a function signature
        (`f : scoped File.Handle -> r`): the callback is handed a handle that
        is closed when it returns (ocap phase 8b).  Desugar removes it from a
        function parameter's arrow and records the attribute
        ["scoped_param:<index>"] on the function; one left anywhere else is
        the typechecker's [scoped_misplaced] error. *)
  | TyNeeds of ty * needs_elem list
    (** [T needs S], a capture set written in a type (ocap phase 8c):
        [a -> b needs c] (bound to the nearest arrow), [(Client needs
        IO.NetConnect("h"))].  The elements are scopes, capture variables, and
        the names of the function's parameters (design §3, §5).  An empty
        list is [needs ()].  The HM typechecker ignores it; the capture pass
        reads it from a public function's signature. *)
  | TyNat of int                     (** Type-level natural literal: 3 *)
  | TyNatOp of nat_op * ty * ty      (** Type-level arithmetic: n + m, n * m *)
  | TyChan of name * name            (** Session-typed channel endpoint: Chan(Role, Protocol) *)
  | TyRefine of ty * name option * expr
    (** Refinement type: [{ T | predicate }] or [{ v : T | predicate }].
        The second field is the binder name ([None] means the implicit [_]).
        The predicate reuses the expression grammar; it is validated against
        the decidable fragment in the typechecker, not the parser. *)

(** Type-level natural number operations. *)
and needs_elem =
  | NeedsVar of name
    (** a capture variable, or a parameter's name: lower case *)
  | NeedsScope of name list * string option
    (** a scope, as a [needs] clause writes one: [IO.FileRead("/srv/")] *)

and nat_op =
  | NatAdd  (** + *)
  | NatMul  (** * *)

(** One arm of a [transitions] block: [ResourceTag: FromState -> ToState via fn_name] *)
type transition = {
  tr_resource : name;   (** The phantom resource tag, e.g. [ConnTag] *)
  tr_from     : name;   (** Source state, e.g. [Closed] *)
  tr_to       : name;   (** Target state, e.g. [Open] *)
  tr_via      : name;   (** The function that performs this transition *)
  tr_span     : span;   (** Span of the whole transition line *)
}

(** Top-level declarations. *)
type decl =
  | DFn of fn_def * span                                        (** fn name(args) do ... end *)
  | DLet of visibility * binding * span                         (** Top-level let binding *)
  | DType of visibility * name * name list * type_def * span    (** Type definition *)
  | DActor of visibility * name * actor_def * span              (** Actor definition *)
  | DProtocol of name * protocol_def * span        (** Protocol (session type) definition *)
  | DMod of name * visibility * decl list * span   (** Nested module *)
  | DSig of name * sig_def * span                  (** Module signature *)
  | DInterface of interface_def * span             (** Interface (typeclass) definition *)
  | DImpl of impl_def * span                       (** Interface implementation *)
  | DExtern of extern_def * span                   (** FFI extern block *)
  | DUse of use_decl * span                        (** Import: use Mod.* or use Mod.{f} *)
  | DAlias of alias_decl * span                    (** alias Long.Name, as: Short *)
  | DNeeds of (name list * string option) list * span
  (** Capability manifest: [needs IO.Network, IO.Clock]
      Each entry is one capability path, e.g. [["IO";"Network"]], paired with an
      optional PATH SCOPE from [needs IO.FileRead("/etc/myapp")].
      [None] means unscoped — any path — which is what every capability
      declared without a scope means, so existing source keeps its meaning.
      Only filesystem capabilities accept a scope; see [March_caps.Cap_scope]. *)
  | DProofCap of name * name option * span
  (** Proof capability declaration: [proof cap Migrated], optionally with a
      runtime DICTIONARY type: [proof cap Live with SessionOps].
      Registers an unforgeable capability that can only be minted inside the
      declaring module.  The optional second component names a record type
      declared in the same module: the type of the dictionary [cap_impl] may
      attach to this capability and [cap_dict] reads back.  [None] — every
      capability written before dictionaries existed — means the capability is
      runtime-erased exactly as before. *)
  | DOpts of string list * span
  (** Module-level capability directives: [`"no_panic"`] from `cap no_panic`.
      The list allows multiple future directives; Phase 3c only uses `"no_panic"`. *)
  | DAlwaysLinearType of linearity * visibility * name * name list * type_def * span
  (** Always-linear type definition: [always_linear type Handle(r, s) = Handle(r)]
      Identical to DType at the value level, but every binding of this type is
      automatically tracked as linear by the typechecker — no per-site [linear] annotation needed.
      The first field is [Linear] for `always_linear type` and [Affine] for its
      twin `always_affine type`, whose every binding is tracked as affine (may
      be dropped, may not be used twice).  Only the typechecker and the
      formatter read it; everything else treats both as a type declaration. *)
  | DTransitions of name * transition list * span
  (** Compiler-enforced state-machine transitions for an always-linear handle type.
      [transitions Handle do R: S1 -> S2 via fn_name ... end]
      The compiler verifies each [via] function has the expected type, and warns
      about functions in the same module that perform undeclared transitions. *)
  | DApp of app_def * span             (** Application entry point: app Name do ... end *)
  | DDeriving of name * name list * span
  (** Derive declaration: [derive Eq, Show for Color]
      name = type name; name list = interface names to derive.
      Expanded to [DImpl] blocks by the desugar pass. *)
  | DSatisfy of name list * name list * span
  (** Satisfy declaration: [satisfy Named, Eq for User, Post]
      first name list = interface names; second = type names.
      Expanded to [DImpl] blocks by the desugar pass using existing functions. *)
  | DTest of test_def * span           (** Test case: test "name" do ... end *)
  | DDescribe of string * decl list * span (** describe "name" do tests end *)
  | DSetup of expr * span              (** Per-test setup: setup do ... end *)
  | DSetupAll of expr * span           (** One-time setup: setup_all do ... end *)

and test_def = {
  test_name : string;    (** Test name string — used for display and filtering *)
  test_body : expr;      (** Test body (block expression, should produce Unit) *)
}

and app_def = {
  app_name     : name;
  app_body     : expr;               (** Returns Supervisor.Spec *)
  app_on_start : expr option;        (** Runs after tree is up *)
  app_on_stop  : expr option;        (** Runs after tree is down *)
}

and use_decl = {
  use_path : name list;        (** Module path, e.g. [Collections] *)
  use_sel  : use_selector;
}

and alias_decl = {
  alias_path : name list;      (** Original module path, e.g. [Collections; HashMap] *)
  alias_name : name;           (** Short name (defaults to last path segment) *)
}

and use_selector =
  | UseAll                     (** .* — import all public names *)
  | UseNames of name list      (** .{f, g} — import named items *)
  | UseSingle                  (** no selector — import the module itself *)
  | UseExcept of name list     (** except: [f, g] — import all except listed *)

(** A function is one or more clauses with the same name.
    Each clause has its own argument patterns and body.
    The compiler groups consecutive fn clauses with the same name.
    After desugaring, multi-clause fns become a single-clause fn with match. *)
and fn_def = {
  fn_name : name;
  fn_vis : visibility;
  fn_doc : string option;       (** Optional doc comment: doc "..." or doc """...""" *)
  fn_attrs : string list;       (** Compiler attributes: @[no_warn_recursion] etc. *)
  fn_ret_ty : ty option;        (** Return type (need only appear on one clause) *)
  fn_clauses : fn_clause list;  (** One or more pattern-matching heads *)
  fn_bounds : (name * ty) list; (** Explicit type-variable bounds: [s : ConnState, ...] *)
  fn_attr_args : (string * expr list) list;
      (** Expression payloads of attributes, by attribute name.
          [@[decreases(e, ...)]] has one (termination design §2.1), and
          [@[deprecated("message")]] has its one string literal (read it with
          [deprecation_of_fn]); each name is also in [fn_attrs], plain. *)
  fn_needs : ((name list * string option) list * span) option;
      (** A per-function capability bound, [fn f(x) needs IO.Console do]:
          the capability paths, each with an optional scope written and
          encoded exactly as in a module [DNeeds]
          ([fn f() needs IO.FileRead("/srv/") do]), and the clause's span.
          [Some ([], _)] is [needs ()], the empty bound.  [None] when no
          clause declares one.  The static checks read only the paths; a
          scope is enforced at run time (ocap phase 4).
          See specs/plans/2026-11-01-per-function-needs-bounds.md. *)
}

and fn_clause = {
  fc_params : fn_param list;    (** Patterns for this clause's arguments *)
  fc_guard : expr option;       (** Optional guard: when expr *)
  fc_body : expr;
  fc_span : span;
  fc_params_span : span;
  (** The parameter list INCLUDING its parentheses — `()` for a nullary
      clause, `(a, b)` otherwise.

      Exists so a diagnostic can offer a mechanical fix that REWRITES the
      parameter list. R1 stage D needs exactly this: it tells a program which
      capabilities its `main` must be granted, and the fix has to turn `()`
      into `(_cap_console : Cap(IO.Console))`. No pre-existing span could
      express that — [fc_span] covers the whole clause (body included) and
      [fn_name.span] covers only the name, so replacing the latter would
      produce `fn main(…)() : ()`.

      For a clause SYNTHESIZED by desugar (default-argument expansion,
      derive, multi-head merging) there are no source parentheses to point
      at, and this is set to the clause's own [fc_span]. Such a clause is
      never the target of a parameter-list fix — the fix is only ever offered
      for a `main` the user wrote. *)
}

(** Function parameters can be patterns (for head matching) or named params. *)
and fn_param =
  | FPPat of pattern              (** Pattern parameter: fn fib(0) *)
  | FPNamed of param              (** Named parameter: fn greet(name : String) *)
  | FPDefault of param * expr     (** Default value: fn greet(name, greeting \\ "Hello") *)

and type_def =
  | TDAlias of ty * (name * ty) list
      (** Type alias: its right-hand side, and its VALUE parameters with their
          sorts (`type Vec(a, n : Int) = {List(a) | len(_) == n}` has [n : Int];
          the declaration's parameter list holds every parameter, type and
          value, in order).  Source aliases are refinement aliases, expanded at
          each use by [March_desugar.Desugar] (refinement-indexed aliases,
          specs/lang/refinement-types.md); value parameters appear only in the
          predicate. *)
  | TDVariant of variant list                  (** Sum type / ADT *)
  | TDRecord of field list                     (** Record type *)

and variant = { var_name : name; var_args : ty list; var_vis : visibility }
and field = { fld_name : name; fld_ty : ty; fld_lin : linearity }

and restart_strategy =
  | OneForOne    (** Only restart the crashed child *)
  | OneForAll    (** Kill and restart all children *)
  | RestForOne   (** Kill and restart children after the crashed one in order *)

(** Per-child restart policy on a supervise block.

    NOTE [Permanent] and [Transient] are behaviourally IDENTICAL in the local
    plane today: both restart on Killed and Crash, neither on Normal. In OTP the
    only difference between them is restart-on-normal-exit, and March's
    [Permanent] deliberately does not restart on a normal exit (do_actor_death
    already guards the supervisor notify with [reason != MARCH_DEATH_NORMAL],
    and changing that would alter every supervise block already written).

    [Transient] exists so a child spec reads the same locally and under
    [stdlib/dist_supervisor.march]'s RestartStrategy, and it will diverge if
    March ever adopts OTP's restart-on-normal Permanent. See
    specs/2026-08-17-supervisor-restart-types-design.md. *)
and restart_type = Permanent | Transient | Temporary

(** How long a supervisor waits for a child to drain when the tree is stopped
    with [stop], from the child spec's optional `shutdown` modifier.

    This governs [stop] only. [kill] is unchanged and always immediate, so no
    program written before graceful shutdown existed can observe this field —
    which is why the default is OTP's 5 seconds rather than [ShutdownBrutal].
    See specs/2026-09-08-supervise-child-spec-design.md §2. *)
and shutdown_spec =
  | ShutdownBrutal        (** `shutdown brutal`: die at once, mailbox discarded *)
  | ShutdownMs of int     (** `shutdown 5000`: drain, hard-kill at the deadline *)
  | ShutdownInfinity      (** `shutdown infinity`: drain to empty, no deadline *)

and supervise_field = {
  sf_name     : name;
  sf_ty       : ty;
  sf_init_args : expr list;
  (** `Child name(e1, e2)`: the child's `init` arguments (D24), evaluated once
      in the supervisor's spawn glue (where the supervisor's own `init`
      params are in scope) and re-supplied verbatim on every respawn. *)
  sf_restart  : restart_type;   (** [Permanent] when the modifier is omitted *)
  sf_shutdown : shutdown_spec;  (** [default_shutdown] when the modifier is omitted *)
}

(** Restart-backoff curve for a supervise block, tunable with the optional
    `backoff base N cap N jitter N%` clause.

    The defaults reproduce the curve that was hardcoded in
    march_supervisor_notify before the clause existed —
    [delay = min(5000, 25 << min(streak-1, 7))] ms with +/-25% jitter — so an
    absent clause is byte-for-byte today's behaviour, which is what keeps
    examples/supervision_strategies.march and the native supervision goldens
    unmoved. See specs/2026-09-08-supervise-child-spec-design.md §5. *)
and backoff_config = {
  bo_base_ms    : int;   (** delay for the second consecutive crash *)
  bo_cap_ms     : int;   (** ceiling the doubling saturates at *)
  bo_jitter_pct : int;   (** +/- this percent of the computed delay; 0 = none *)
}

and supervise_config = {
  sc_fields       : supervise_field list;
  sc_strategy     : restart_strategy;
  sc_max_restarts : int;
  sc_window_secs  : int;
  sc_order        : name list;   (** declared field order for rest_for_one *)
  sc_backoff      : backoff_config;  (** [default_backoff] when the clause is absent *)
}

and actor_def = {
  actor_state    : field list;
  actor_init_params : param list;
  (** `init(env : T, …) { … }` (D24): parameters supplied at `spawn(A, …)`,
      in scope in [actor_init] only.  [] for the bare `init { … }` form. *)
  actor_init     : expr;
  actor_handlers : actor_handler list;
  actor_supervise : supervise_config option;   (** Some = supervisor actor *)
  actor_compat   : string;                     (** @compat policy: "full" | "forward" | "any" *)
  actor_invariant : expr option;               (** @invariant predicate, if any *)
  actor_mailbox  : (int * int) option;         (** `mailbox N policy`: (limit, policy int) *)
  actor_remote   : bool;                       (** `@[remote]`: generate `<Actor>_Remote.dispatch` (Desugar_remote) *)
  actor_on_stop  : actor_handler option;
  (** `on_stop do ... end`: the terminate callback (OTP's terminate/2). Runs
      on the actor's own thread after a graceful [Actor.stop] drain, with
      [state] and [self] in scope; its value is discarded. Never runs on
      [kill]/`shutdown brutal`, is cut off by the stop deadline, and a panic
      inside it is logged and the NORMAL death proceeds. Stored as a handler
      named [on_stop] with no params so body walkers can treat it like one
      ([actor_body_handlers]) — it is NOT a message constructor.
      See specs/lang/actors.md. *)
  actor_migrate : (name * expr) option;
  (** `migrate old -> { total: old.count }` (todo
      2026-11-06-hcr-derive-field-rename): the non-mechanical part of a hot
      deploy's state migration.  The binder names the deployed state; the body
      is a record literal giving the new fields whose value moves or converts
      data.  With a deployed baseline, Desugar_migrate_derive writes the whole
      `<actor>_migrate_state` from it (the clause's fields, kept fields copied,
      other added fields from `init`).  Without one it derives nothing and the
      clause is inert.  Nothing else reads it. *)
  actor_internal : bool;
  (** `@[stdlib_internal]` on a stdlib actor: code outside the standard
      library can neither spawn it nor build one of its messages (the
      typechecker's [ECon] gate). For actors whose messages carry raw
      descriptors (ocap phase 2b; `NodeQueue.Writer`, the cluster node). *)
}

and actor_handler = {
  ah_msg    : name;
  ah_params : param list;
  ah_ensures : expr option;
  (** `on Msg(…) ensures P do … end` (two-state specs): a guarantee about
      the state the handler returns.  `state` and the bare field names read
      the RETURNED state, `old(e)` reads [e] of the state the message
      arrived with, and the message's parameters are in scope.  Proof-only:
      the refinement checker proves it per handler (Refine_check, DActor);
      nothing runs it. *)
  ah_body   : expr;
}

and protocol_def = {
  proto_steps : protocol_step list;
  proto_attrs : string list;
  (** Compiler attributes on the declaration.  [@[endpoints]] asks the
      desugarer to generate typed session endpoints for every role
      (lib/desugar/desugar_endpoints.ml); nothing else is accepted. *)
}

and protocol_step =
  | ProtoMsg of name * name * ty * name option            (** [label:] Sender -> Receiver : MsgType;
                                                              the label, when present, names the
                                                              message ([@[endpoints]] uses it
                                                              instead of [Msg_<S>_<R>_<k>]) *)
  | ProtoLoop of protocol_step list * bool                (** loop do ... end; [true] for
                                                              `loop atomic do ... end`, whose
                                                              head is not a drain point (D27) *)
  | ProtoChoice of name * (name * protocol_step list) list  (** choose by Role: label -> steps *)
  | ProtoStop of span                                     (** stop — exits an enclosing loop *)
  | ProtoMayCrash of name list * span                     (** may crash A, B: the roles that may crash *)
  | ProtoCrashOr of protocol_step * protocol_step list * span
      (** A -> B : T or crash do ... end: a [ProtoMsg] with the steps that follow
          if its sender crashes before sending (2026-09-20 crash branches) *)
  | ProtoRoleNeeds of name * name list * span
      (** role R needs IO.FileWrite, IO.NetConnect: the role's capability
          GRANT, each path dot-joined into one [name] ([txt] = "IO.FileWrite",
          its span the path's).  A claim about the role's CODE, not the wire:
          it must precede every message step, the typechecker collects it into
          [env.role_grants] and bounds the role's bodies by it
          ([check_role_grants]), the generator threads one [Cap(P)] parameter
          per path through the role's body type (D34), and the protocol
          fingerprint EXCLUDES it, so two nodes with different grants still
          talk (distributed-deploys plan, II.2). *)

(** Interface (typeclass) definition:
    interface Eq(a) do ... end *)
and interface_def = {
  iface_name : name;
  iface_param : name;                    (** The type parameter: a in Eq(a) *)
  iface_superclasses : (name * ty list) list;  (** Superclass constraints *)
  iface_assoc_types : assoc_type_decl list;    (** Associated type declarations *)
  iface_methods : method_decl list;
  iface_laws : fn_def list;
    (** Laws: [@[lemma] fn name(params) : {Unit | P}] with no body.  Every
        impl must satisfy each one ([Interface_laws] turns it into a lemma
        per impl). *)
}

and assoc_type_decl = {
  at_name : name;
  at_constraints : ty list;              (** Constraints on the associated type *)
}

and method_decl = {
  md_name : name;
  md_ty : ty;                            (** Method type signature *)
  md_default : expr option;              (** Optional default implementation *)
  md_needs : (name list list * span) option;
    (** [fn m : t needs A.B, C]: a capability bound every impl of [m] (and
        the default body) is checked against.  Paths only (no scope).  A
        check on impls only, never part of [m]'s type, so it threads nothing
        through callers or [when] constraints. *)
}

(** Interface implementation:
    impl Eq(Int) do ... end
    impl Eq(a) for List(a) when Eq(a) do ... end *)
and impl_def = {
  impl_iface : name;                    (** Which interface *)
  impl_ty : ty;                         (** For which type *)
  impl_constraints : (name * ty list) list;  (** when clauses *)
  impl_assoc_types : (name * ty) list;       (** Associated type assignments *)
  impl_methods : (name * fn_def) list;       (** Method implementations *)
}

(** Module signature:
    sig Name do ... end *)
and sig_def = {
  sig_types : (name * name list) list;   (** Opaque type declarations: type Tree(a) *)
  sig_fns : (name * ty) list;            (** Function signatures: fn insert : ... *)
}

(** FFI extern block:
    extern "libc" : Cap(LibC) do ... end *)
and extern_def = {
  ext_lib_name : string;                 (** C library name *)
  ext_cap_ty : ty;                       (** Capability type for this library *)
  ext_fns : extern_fn list;              (** Foreign function declarations *)
}

and extern_fn = {
  ef_name : name;
  ef_params : (name * ty) list;          (** Parameter names and types *)
  ef_param_consumed : bool list;         (** Per-param: true if `consume` (ownership transferred to the binding) *)
  ef_blocking : bool;                    (** `blocking fn`: dispatch on an OS thread, yield the green thread *)
  ef_raises : bool;                      (** `raises fn`: env-routed errors — binding takes march_env*, returns bare Ok payload, calls march_raise for Err *)
  ef_ret_ty : ty;                        (** Return type *)
  ef_symbol : string option;             (** Explicit C symbol; default <lib>_<fn> *)
}

(** A module is a list of declarations. *)
type module_ = { mod_name : name; mod_decls : decl list }

(** Input to the REPL: a declaration, a bare expression, or EOF. *)
type repl_input =
  | ReplDecl of decl
  | ReplExpr of expr
  | ReplLetQ of pattern * expr
  | ReplLetStar of pattern * expr
      (** [let* p = e] at the prompt.  Unlike [ReplLetQ], which is hardwired
          to [Result], this binds through the value's own [flat_map] -- see
          [specs/lang/let-star-generalized-bind.md] and the REPL semantics
          note in [lib/repl/repl.ml]. *)
  | ReplEOF

(** Literal formatter matching ppx_deriving.show output — used by tir.ml's [@@deriving show]. *)
let pp_literal fmt = function
  | LitInt n    -> Format.fprintf fmt "(@[<hov2>Ast.LitInt@ %d@])" n
  | LitFloat f  -> Format.fprintf fmt "(@[<hov2>Ast.LitFloat@ %g@])" f
  | LitString s -> Format.fprintf fmt "(@[<hov2>Ast.LitString@ %S@])" s
  | LitBool b   -> Format.fprintf fmt "(@[<hov2>Ast.LitBool@ %b@])" b
  | LitAtom a   -> Format.fprintf fmt "(@[<hov2>Ast.LitAtom@ %S@])" a

let show_literal x = Format.asprintf "%a" pp_literal x

(* A capture set as written: one element bare, several in parentheses
    ([needs c], [needs (c, IO.Console)]), none as [needs ()]. *)
let show_needs_elem = function
  | NeedsVar n -> n.txt
  | NeedsScope (path, scope) ->
    String.concat "." (List.map (fun (n : name) -> n.txt) path)
    ^ (match scope with Some s -> "(" ^ s ^ ")" | None -> "")

let show_needs (es : needs_elem list) : string =
  match es with
  | [ e ] -> show_needs_elem e
  | es -> "(" ^ String.concat ", " (List.map show_needs_elem es) ^ ")"

(** Surface type expression renderer — used in LSP hover and error messages. *)
let rec show_ty = function
  | TyCon (n, []) -> n.txt
  | TyCon (n, args) ->
    Printf.sprintf "%s(%s)" n.txt (String.concat ", " (List.map show_ty args))
  | TyVar n -> n.txt
  (* A definer the parser made from `D -> Bool[p]` (multi-arg design
     2026-10-18 §9 phase 3): its domains carry synthetic binders `$x…` (which
     cannot be lexed, so only the parser makes them) and print as written. *)
  | TyArrow (TyRefine (d, Some { txt; _ }, ELit (LitBool true, _)), b)
    when String.length txt >= 2 && String.sub txt 0 2 = "$x" ->
    show_ty (TyArrow (d, b))
  | TyArrow (a, b) -> Printf.sprintf "%s -> %s" (show_ty a) (show_ty b)
  | TyTuple ts -> Printf.sprintf "(%s)" (String.concat ", " (List.map show_ty ts))
  | TyRecord flds ->
    let fs = List.map (fun (n, t) -> Printf.sprintf "%s : %s" n.txt (show_ty t)) flds in
    Printf.sprintf "{ %s }" (String.concat ", " fs)
  | TyScoped t -> "scoped " ^ show_ty t
  | TyNeeds (t, es) -> Printf.sprintf "%s needs %s" (show_ty t) (show_needs es)
  | TyLinear (Linear, t) -> "linear " ^ show_ty t
  | TyLinear (Affine, t) -> "affine " ^ show_ty t
  | TyLinear ((Unrestricted | Ghost), t) -> show_ty t
  | TyNat n -> string_of_int n
  | TyNatOp (NatAdd, a, b) -> Printf.sprintf "%s + %s" (show_ty a) (show_ty b)
  | TyNatOp (NatMul, a, b) -> Printf.sprintf "%s * %s" (show_ty a) (show_ty b)
  | TyChan (role, proto) -> Printf.sprintf "Chan(%s, %s)" role.txt proto.txt
  (* The abstract-refinement shorthand `T[p]`: the parser marks it with the
     binder `_`, which a user cannot write, so it prints back as written. *)
  | TyRefine (base, Some { txt = "_"; _ }, EApp (EVar p, [ EVar { txt = "_"; _ } ], _)) ->
    Printf.sprintf "%s[%s]" (show_ty base) p.txt
  (* The definer's codomain: the same marker on `{Bool | _ == p(…)}`, which
     only the parser's `D -> Bool[p]` rewrite produces. *)
  | TyRefine (base, Some { txt = "_"; _ },
              EApp (EVar { txt = "=="; _ }, [ EVar { txt = "_"; _ }; EApp (EVar p, _, _) ], _)) ->
    Printf.sprintf "%s[%s]" (show_ty base) p.txt
  | TyRefine (base, None, _) -> Printf.sprintf "{ %s | ... }" (show_ty base)
  | TyRefine (base, Some v, _) ->
    Printf.sprintf "{ %s : %s | ... }" v.txt (show_ty base)

(** The expressions a proof statement contains, in source order (the
    asserted predicate or the calc chain's terms, then the hints / body). *)
let proof_children (p : proof) : expr list =
  match p with
  | PAssertBy (e, hints) -> e :: hints
  | PExistsBy (e, witness) -> [e; witness]
  | PReveal f -> [ f ]
  | PWithFuel (f, _, body) -> f :: body
  | PCalc (e0, steps) -> e0 :: List.concat_map (fun s -> s.cs_rhs :: s.cs_hint) steps

(** Rebuild a proof statement with [f] applied to every expression it holds. *)
let map_proof (f : expr -> expr) (p : proof) : proof =
  match p with
  | PAssertBy (e, hints) -> PAssertBy (f e, List.map f hints)
  | PExistsBy (e, witness) -> PExistsBy (f e, f witness)
  | PReveal e -> PReveal (f e)
  | PWithFuel (e, n, body) -> PWithFuel (f e, n, List.map f body)
  | PCalc (e0, steps) ->
    PCalc (f e0, List.map (fun s -> { s with cs_rhs = f s.cs_rhs; cs_hint = List.map f s.cs_hint }) steps)

(** Compact expression summary — used in test failure messages. *)
let show_expr = function
  | ELit (LitInt n, _) -> string_of_int n
  | ELit (LitFloat f, _) -> string_of_float f
  | ELit (LitString s, _) -> Printf.sprintf "%S" s
  | ELit (LitBool b, _) -> if b then "true" else "false"
  | ELit (LitAtom a, _) -> ":" ^ a
  | EVar n -> "EVar(" ^ n.txt ^ ")"
  | EApp _ -> "EApp(...)"
  | ECon (n, args, _) ->
    Printf.sprintf "ECon(%s, [%d args])" n.txt (List.length args)
  | ELam _ -> "ELam(...)"
  | EBlock _ -> "EBlock(...)"
  | ELet _ -> "ELet(...)"
  | EMatch _ -> "EMatch(...)"
  | ETuple _ -> "ETuple(...)"
  | ERecord _ -> "ERecord(...)"
  | ERecordUpdate _ -> "ERecordUpdate(...)"
  | EField (_, n, _) -> Printf.sprintf "EField(_, %s, _)" n.txt
  | EIf _ -> "EIf(...)"
  | ERestrict _ -> "ERestrict(...)"
  | EMock _ -> "EMock(...)"
  | ECond _ -> "ECond(...)"
  | EPipe _ -> "EPipe(...)"
  | EAnnot _ -> "EAnnot(...)"
  | EHole _ -> "EHole(...)"
  | EAtom (a, _, _) -> "EAtom(:" ^ a ^ ")"
  | ESend _ -> "ESend(...)"
  | ESpawn _ -> "ESpawn(...)"
  | EResultRef _ -> "EResultRef(...)"
  | EDbg _ -> "EDbg(...)"
  | ELetFn _ -> "ELetFn(...)"
  | ELetQ _ -> "ELetQ(...)"
  | ELetStar _ -> "ELetStar(...)"
  | EAssert _ -> "EAssert(...)"
  | ESigil _ -> "ESigil(...)"
  | ERefineMsg _ -> "ERefineMsg(...)"
  | EProof _ -> "EProof(...)"

(** The restart-backoff curve a `supervise` block gets when it declares no
    `backoff` clause: exactly the constants that were hardcoded in the runtime
    before the clause existed. Parser, interpreter and lowering all read this
    one value, so "the default" cannot drift between them. *)
let default_backoff = { bo_base_ms = 25; bo_cap_ms = 5000; bo_jitter_pct = 25 }

(** How long [stop] waits for a child with no `shutdown` modifier: OTP's five
    seconds. Safe as a default precisely because it is unobservable to older
    programs — `stop` did not exist when they were written, and `kill` does not
    consult it. *)
let default_shutdown = ShutdownMs 5000

(** Runtime encoding of a [shutdown_spec], shared by lowering and the
    interpreter: -1 infinity, 0 brutal, otherwise the millisecond budget. *)
let shutdown_ms = function
  | ShutdownInfinity -> -1
  | ShutdownBrutal   -> 0
  | ShutdownMs n     -> n

(** Every handler-shaped body of an actor: its message handlers, then its
    `on_stop` callback if it has one. For walkers that only care about the
    CODE an actor runs (capability, lint, refinement, LSP walks). Anything
    that treats [ah_msg] as a message constructor must use [actor_handlers]
    instead: `on_stop` is not a message. *)
let actor_body_handlers (a : actor_def) : actor_handler list =
  match a.actor_on_stop with
  | None -> a.actor_handlers
  | Some h -> a.actor_handlers @ [h]

(** [Actor.inspect_state] (observe plan R4): a state field whose declared
    type has no printable value (it mentions a function, a type variable or
    a session channel) renders as this text on both backends instead of
    through [to_string], which has no [Show] to pick for it. *)
let rec inspect_unprintable_ty (t : ty) : bool =
  match t with
  | TyArrow _ | TyVar _ | TyChan _ -> true
  | TyCon (_, args) | TyTuple args -> List.exists inspect_unprintable_ty args
  | TyRecord fs -> List.exists (fun (_, t) -> inspect_unprintable_ty t) fs
  | TyLinear (_, t) | TyScoped t | TyNeeds (t, _) | TyRefine (t, _, _) -> inspect_unprintable_ty t
  | TyNat _ | TyNatOp _ -> false

(** The text such a field renders as; [None] means it prints normally. *)
let inspect_field_placeholder (t : ty) : string option =
  if inspect_unprintable_ty t then Some "<opaque>" else None

(** The message of a function's [@[deprecated("message")]] attribute, if it
    carries one (specs/lang/compatibility.md, "How something is deprecated"). *)
let deprecation_of_fn (fd : fn_def) : string option =
  match List.assoc_opt "deprecated" fd.fn_attr_args with
  | Some [ ELit (LitString msg, _) ] -> Some msg
  | _ -> None

(** Builtins that generated code (a `derive`d `Hash`, `Show` or `Json` body) calls
    under a spelling no program can declare or shadow: the lexer has no
    identifier starting with `$`.  A derived body used to call the bare name,
    so a user's own `fn float_to_int` captured the call.  Each engine binds
    the alias to the builtin itself: the typechecker's base env, the
    interpreter's builtin tail, and lowering (which emits the bare builtin
    name before any user fn can shadow it).
    specs/progress/2026-12-16-derived-impl-bare-builtin-calls-capturable.md *)
let unshadowable_builtins : (string * string) list =
  [ ("$int_wrapping_add", "int_wrapping_add");
    ("$int_wrapping_mul", "int_wrapping_mul");
    ("$int_and", "int_and");
    ("$int_shl", "int_shl");
    ("$float_to_int", "float_to_int");
    ("$to_string", "to_string");
    (* A derived `Show` quotes a String field the way the prelude's container
       impls quote an element.  `__show_elem` is stdlib-only by name; this
       alias is how a user module's generated impl reaches it.
       specs/progress/2026-12-16-derive-show-string-fields-unquoted.md *)
    ("$show_elem", "__show_elem") ]

(** The callee a string interpolation `"${e}"` is desugared to (the parser's
    [desugar_interp]): the builtin [to_string], spelled so no binding can
    capture it.  It used to be the bare `to_string`, so a glob import of a
    module exporting one (`use Json.*`, `use Toml.*`, `use Yaml.*`) or a
    module's own `fn to_string` took over every interpolation in scope.  Every
    pass that recognises an interpolation hole (the ~H lowering, the template
    scanner, the formatter) matches this name.
    specs/progress/2026-12-19-glob-import-to-string-breaks-interpolation.md *)
let interp_to_string : string = "$to_string"

(** The name a program wrote for callee [n]: an [unshadowable_builtins]
    alias is generated code's spelling of the bare builtin, so anything shown
    to a user (a report line, a diagnostic) names the bare one. *)
let source_name (n : string) : string =
  match List.assoc_opt n unshadowable_builtins with
  | Some bare -> bare
  | None -> n
