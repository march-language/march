(** The type environment: what is in scope, and how it is entered and left.

    [lin_entry], [ctor_info], [import_entry], [import_index], [proto_info],
    [StrMap], [ref_record], the 392-line [env] record itself, [make_env], the
    [lookup_*] / [resolve_qualified_*] / [suggest_*] family, the [bind_*]
    binders, and [generalize] / [instantiate].  Lifted verbatim out of
    [Typecheck] (§7–§8) on 2026-08-26; its only dependencies are three names
    from [Typecheck_types] ([session_ty], [fresh_var], [repr]).

    [open Typecheck_types], not [include]: [Typecheck] includes both modules,
    and including the type language twice would be a multiple-definition
    error.  [open] keeps the names visible here without re-exporting them.

    As in [Typecheck_types], the mutable cells this band declares stay single
    physical cells — [include] aliases them rather than copying them.

    See specs/plans/2026-08-19-compiler-file-decomposition.md (Phase 6,
    Task 6.3). *)

open Typecheck_types

(* =================================================================
   §7  Type environment
   ================================================================= *)

(** Linear-use record: name, qualifier, "has been used" flag. *)
type lin_entry = {
  le_name : string;
  le_lin  : Ast.linearity;
  le_used : bool ref;
  le_first_use : Ast.span option ref;
  (** Span of the use that consumed this value, recorded when [le_used] is
      first set. A double-use error is about a RELATIONSHIP between two sites,
      and reporting only the second one leaves the reader to find the first by
      hand — so the diagnostic points at both. Kept in step with [le_used]
      everywhere that flag is saved and restored (see [iter_arms_linear]). *)
  le_pending : ty option;
  (** [Some t] for a parameter bound while its type [t] was still an unbound
      variable, so its linearity could not be decided yet.  Its uses are
      recorded but not judged ([le_lin] stays [Unrestricted]); the scope's close
      resolves [t] and judges them.  See [bind_pending]. *)
  le_dup : Ast.span option ref;
  (** For a pending entry: the first use made while [le_used] was already set,
      i.e. the would-be "used more than once".  Not saved or restored across
      paths: a duplicate within any one path is real. *)
  le_mixed : Ast.span option ref;
  (** For a pending entry: the branch construct at which it was consumed on
      some paths that fall through but not on others.  Judged, like
      [le_dup], once the scope's close knows whether it is linear. *)
  le_where : (Ast.span * string) list ref;
  (** Where a consuming use sits, keyed by its span, when that is worth saying
      in a "used more than once" label: "in the `Some(v)` arm", "in the `else`
      branch", "inside a closure … each iteration consumes it".  Recorded by
      the branch join and the capture check; keyed by span, so it needs no
      save/restore across paths.  Innermost description wins. *)
  le_exit : Err.label list ref;
  (** Set by the branch join when the value was consumed only on paths that
      never return: labels naming the fall-through path that left without
      consuming it, for [linear_never_used] to point at instead of only the
      binding. *)
  le_poisoned : bool ref;
  (** Set when a use of this value sits inside an expression whose type
      check failed and came out [TError] (§X3 poison): `snik(t)` with `snik`
      misspelled, or `t.foo` on a non-record.  The value's consumption is then
      unknown, so no linearity error follows on it; the type error already
      rejects the program. *)
}

(** Constructor info — populated from [DType] declarations.
    Describes one variant of a sum type so we can give [ECon] and
    [PatCon] real types instead of fresh variables. *)
type ctor_info = {
  ci_type    : string;           (** Parent type name, e.g. "Result" *)
  ci_params  : string list;      (** Type param names in declaration order *)
  ci_arg_tys : Ast.ty list;      (** Surface arg types of this constructor *)
  ci_vis     : Ast.visibility;   (** Constructor visibility (Public/Private) *)
  ci_module  : string;
  (** Declaring module of this constructor's parent type (empty at top level /
      prelude).  Additive metadata: [ci_type] is the BARE parent-type name and
      is deliberately kept bare for cross-module unification (see
      [prebind_mod_members]'s reverted qualified-ci_type experiment), so two
      same-named types' constructors are indistinguishable by [ci_type] alone.
      [ci_module] disambiguates them for [ctors_for_type]'s exhaustiveness
      universe, which otherwise merges a user `Handle`'s ctors with stdlib's
      same-named `Handle` (linear-L4 ctor cross-talk), AND — since the FQN
      dispatch-identity plan's Task 1 — is part of [add_ctor]'s structural
      dedup key, so two DIFFERENT modules' identically-shaped ctors (e.g. both
      a nullary `Shared`) are kept as distinct candidates instead of the
      second collapsing onto the first. It still feeds NO codegen/mangling/
      dispatch, so this is byte-identical at the backend for any program that
      does not hit this exact double-collision shape.  First metadata slice of
      the module-qualified ctor identity in
      specs/plans/2026-07-17-fqn-type-ctor-identity.md (Stage 4). *)
  ci_is_actor_msg : bool;
  (** True iff this constructor is an actor message handler's auto-registered
      ctor (an `on Msg(...)` arm), i.e. [ci_type] is some `<Actor>_Msg`.  Set
      at the three DActor registration sites; [false] everywhere else INCLUDING
      the actor's own zero-arg name ctor (used by `spawn`, not a message).
      The [ECon] typing arm reads this to decide whether to run
      [check_sendable] over the constructor's instantiated argument types —
      message payloads may not carry a mutable-buffer type (RingBuf,
      NativeIntArr, NativeFloatArr); ordinary user ADTs are unrestricted.
      Exactly one site (the cross-module [ExCtor] reconstruction, which only
      has an exported name+arity to work from, not the original record) can't
      set this from a known-true/false fact and instead derives it from the
      same "_Msg" suffix [Tir_names.is_actor_msg_name] uses post-lowering —
      justified there and ONLY there, because the export bridge is the one
      place this record is rebuilt from strictly less information than it
      started with. *)
  ci_reply : Ast.ty option;
  (** [Some t] iff this is a call constructor: an actor message whose
      handler's first parameter is annotated [Reply(t)]. The reply channel
      is not a constructor argument ([ci_arg_tys] omits it), and the
      constructor builds an [Actor.Request(<msg type>, t)], which only
      [Actor.call] takes (specs/2026-12-15-typed-actor-call-design.md). *)
}

(** One entry in the import tracker — records an imported name or alias and
    whether it was referenced at least once during typechecking. *)
type import_entry = {
  ie_span    : Ast.span;
  ie_desc    : string;              (** human-readable warning message *)
  ie_matches : string -> bool;      (** does looking up [name] count as "using" this? *)
  ie_used    : bool ref;
  ie_used_names : (string, unit) Hashtbl.t;
  (** WHICH of this import's names were actually referenced.  [record_use]
      already computes this -- the index hit tells us precisely which imported
      name a reference resolved to -- and until now it was collapsed to
      [ie_used] and discarded.  Demand-driven capability propagation (Check 4)
      consumes it: an importer inherits only the capabilities of the functions
      it actually references, not the imported module's whole set.

      Bare names for the exact-name index (a rebound short name from
      `import M`), FULL DOTTED names for the prefix index (a qualified
      `M.foo` reference under `use M`).  Both spellings are resolved against
      the closure table by [check_module_needs]. *)
}

(* Index bookkeeping for [record_use]'s import-tracker lookup.  [record_use]
   runs once per EVar in the WHOLE combined program (stdlib + every
   auto-discovered file), so it must not re-scan the full [import_tracker]
   list (whose length is O(total use/import/alias decls across the whole
   program)) on every call -- that pairing is O(var-refs * imports), which
   is quadratic-and-then-some on a multi-hundred-file project.  Instead each
   entry is also indexed by every literal name it can EXACT-match (module
   short names / aliased names) into [ie_exact_index], and by its
   qualification prefix (the module/alias name before the dot) into
   [ie_prefix_index], so [record_use] does two O(1)-average Hashtbl lookups
   instead of an O(n) scan.  This mirrors -- but does not replace -- each
   entry's original [ie_matches] closure, which remains the source of truth
   used at entry-creation time to populate the index (no behavior change,
   just no longer scanning the flat list at lookup time). *)
type import_index = {
  ie_exact_index  : (string, import_entry list) Hashtbl.t;
  (** name -> entries that match it via an EXACT name (short_names / n.txt /
      short_name), populated with the same names the closures compare against. *)
  ie_prefix_index : (string, import_entry list) Hashtbl.t;
  (** prefix root (mod_str for Use*, alias short_name for DAlias) -> entries
      that also accept a qualified reference under that prefix.  [record_use]
      only consults this when the looked-up name contains a '.'. *)
}

let make_import_index () =
  { ie_exact_index = Hashtbl.create 64; ie_prefix_index = Hashtbl.create 16 }

let import_index_add_exact idx key entry =
  let prev = try Hashtbl.find idx.ie_exact_index key with Not_found -> [] in
  Hashtbl.replace idx.ie_exact_index key (entry :: prev)

let import_index_add_prefix idx key entry =
  let prev = try Hashtbl.find idx.ie_prefix_index key with Not_found -> [] in
  Hashtbl.replace idx.ie_prefix_index key (entry :: prev)

(** Computed session-type information for a declared [protocol].
    Stored in [env.protocols] after [DProtocol] is checked. *)
type proto_info = {
  pi_def         : Ast.protocol_def;
  pi_projections : (string * session_ty) list;  (** role → local session type *)
  pi_span        : Ast.span;
  pi_positions   : (string * (session_ty * March_ast.Protocol_states.pos) list) list;
      (** role → each state of its projection with its place in the protocol's
          steps, for the diagram ([March_ast.Protocol_states.diagram]); a state
          whose place is not certain is absent. *)
}

module StrMap = Map.Make(String)

(** A resolved reference recorded during typechecking: [callee] used a
    declaration that [caller] (both fully-qualified "Mod.name") owns, at
    [ref_file]:[ref_line]. Populated only where resolution already succeeds —
    never a textual guess. *)
type ref_record = {
  callee   : string;
  caller   : string;
  ref_kind : [ `Call | `Ctor | `TypeRef ];
  ref_file : string;
  ref_line : int;
}

(** Qualify [name] with [modname] the one way every [ref_record] site should:
    ["Mod.name"], or bare [name] when [modname] is empty. An empty module
    name shows up for prelude constructors ([Cons]/[Nil]/[Some]/[None]/[Ok]/
    [Err], whose [ci_module] is "") and for the bare-module case generally —
    without this, ad-hoc `modname ^ "." ^ name` concatenation at each
    recording site produces a callee/caller literally starting with "." for
    those references, which [Search.search_callers]'s query-side lookup can
    never match (its own [qualified_of] already treats an empty module name
    this way). Shared by the [EVar]/[ECon]/[TyCon] reference-recording hooks
    so the convention can't drift between them. *)
let qualify_ref_name (modname : string) (name : string) : string =
  if modname = "" then name else modname ^ "." ^ name

(** Where a per-function capability bound came from.  [Fn_decl] is written
    on the function itself (phase 1); [Iface_method] is inherited from an
    interface method's [needs] ([impl_ty = None] for the interface's own
    default body); [Impl_method] is an impl method's own bound, which lies
    within its interface's.  The diagnostic wording depends on it, and every
    origin but [Fn_decl] is an impl or default body reached through a dispatch
    node, which [check_fn_bounds] reports only where a violation is. *)
type bound_origin =
  | Fn_decl
  | Iface_method of { iface : string; impl_ty : string option }
  | Impl_method of { iface : string; impl_ty : string }
  | Restrict_block of string
      (** a literal `restrict` block (ocap phase 5): its kinds bound the
          block's own reach; the payload is where it is,
          [<source basename>:<line>] *)
  | Dep_grant of { pkg : string; manifest : string; text : string }
      (** a dependency grant (ocap phase 6, decision 10): its kinds bound
          the code of package [pkg] that is reached from outside it; the
          bound point is keyed [<pkg>$grant], [manifest] is
          [<forge.toml>:<line>] and [text] the grant as written *)

(** A literal `restrict` block's own reach, recorded beside its bound point
    rather than in [own_cap_closures]/[fn_refs]: nothing calls a block, and
    the closure tables are projected unfiltered (the hot-reload manifest,
    `march caps`), so a block must not appear there as a function.
    [ro_owner] is the enclosing function's key (its references resolve
    against that function's module); [ro_ops] are the block's own
    capability operations, (capability, operation, call span), lambdas made
    in it included; [ro_refs] its references to named functions and spawned
    actors, (name as written, call span or the block's, how it is used). *)
type ref_use = Ref_call | Ref_value | Ref_spawn
type restrict_owner = {
  ro_owner : string;
  ro_ops : (string * string * Ast.span) list;
  ro_refs : (string * Ast.span * ref_use) list;
}

(** A dependency grant's reach (ocap phase 6, decision 10), recorded beside
    its bound point [<pkg>$grant] as a restrict block's is: [go_refs] are the
    references from code outside package [go_pkg] into it, (the package
    function's key, the outside use's span, the outside caller's key, how it
    is used), filled by [Typecheck.check_dep_grants] from [fn_refs]; [go_ops]
    are the package's module-level bindings (key, span), recorded by
    [check_module_needs]: they run whether or not anything calls them. *)
type grant_owner = {
  go_pkg : string;
  mutable go_refs : (string * Ast.span * string * ref_use) list;
  mutable go_ops : (string * Ast.span) list;
}

(** A bound to check: its capability paths, the span of the [needs] clause
    that set it (the interface's, for an inherited bound), the bounded
    declaration's own span, and its origin. *)
type fn_bound = {
  fb_caps : string list;
  fb_span : Ast.span;
  fb_site : Ast.span;  (** the bounded declaration's name: reported at when [fb_span] has no source (a built-in interface) *)
  fb_origin : bound_origin;
}

(** The type the typechecker synthesises for actor [actor]'s messages: every
    handler's message constructor has this [ci_type].  The one spelling every
    site uses (and the refinement checker, which counts it as a declarant of
    that type name). *)
let actor_msg_type_name (actor : string) : string = actor ^ "_Msg"

(** The [env.ctors] keys an actor message constructor is registered under:
    bare `<Msg>`, and the actor-qualified `<Actor>.<Msg>`, `<Actor>_Msg.<Msg>`
    and (nested) `<Mod>.<Actor>.<Msg>`, so a message whose name another actor
    or type shares can still be written unambiguously. *)
let actor_msg_ctor_keys ~(ci_module : string) (actor : string) (msg : string) : string list =
  msg :: (actor ^ "." ^ msg) :: (actor_msg_type_name actor ^ "." ^ msg)
  :: (if ci_module = "" then [] else [ ci_module ^ "." ^ actor ^ "." ^ msg ])

(** The SPELLING half of the `<Actor>.Msg` alias ([Typecheck_unify.actor_msg_alias]
    adds the scope checks): [Some "<Actor>_Msg"] when [name] is `<Actor>.Msg`
    or `M.<Actor>.Msg`. *)
let actor_msg_alias_target (name : string) : string option =
  let sfx = ".Msg" in
  let n = String.length name and k = String.length sfx in
  if n <= k || String.sub name (n - k) k <> sfx then None
  else
    let prefix = String.sub name 0 (n - k) in
    let actor = match String.rindex_opt prefix '.' with
      | None -> prefix
      | Some i -> String.sub prefix (i + 1) (String.length prefix - i - 1) in
    Some (actor_msg_type_name actor)

(** One [CField] constraint waiting for the record's type to be known. *)
type field_need = {
  need_rec  : ty;
  need_name : string;
  need_ty   : ty;
  need_site : constraint_site option;
  need_read : bool;   (** the program reads the field: only the message differs *)
}

type env = {
  in_symbolic_predicate : bool;
  in_logical_predicate : bool;
  in_proof_hints : bool;
  vars    : scheme StrMap.t;               (** Term variable → scheme *)
  types   : int StrMap.t;                  (** Type constructor name → arity *)
  ctors   : ctor_info list StrMap.t;       (** Data constructor name → all infos (head = most recent) *)
  records : (string list * (string * Ast.ty) list) StrMap.t;
    (** Named record type definitions: name → (type_params, [(field, surface_ty)]) *)
  ty_aliases : (string list * Ast.ty) StrMap.t;
    (** Transparent type aliases ([Ast.TDAlias]): name → (type_params, right-hand
        surface type).  [surface_ty] substitutes the arguments for the parameters
        and resolves the right-hand side instead of building a nominal [TCon], so
        an alias is the type it names — including its `always_linear` discipline,
        which belongs to the type the alias expands to, not to the alias.

        The parser has no alias syntax; the only aliases today are generated
        (`@[endpoints]` emits `Entry` per role module, naming that role's first
        state).  Generated aliases are registered under their QUALIFIED name
        only, never the bare one: every role module of a protocol declares
        `Entry`, and types share one flat namespace, so a bare `Entry` would
        resolve to whichever role happened to be registered first. *)
  level   : int;                           (** Current generalization level *)
  lin     : lin_entry list;                (** Linear/affine use tracking *)
  errors  : Err.ctx;
  pending_constraints : (constraint_ * constraint_site option) list ref;
  (** Accumulated use-site constraints, each with the use that produced it *)
  pending_fields : field_need list ref;
  (** What the code checked so far needs of records whose type is not known
      yet (the [CField] constraints).  Kept apart from [pending_constraints]
      because a field read looks a field's type up here, and because the
      entries are settled before each generalization, not only at the end of a
      declaration: see [Typecheck.settle_fields]. *)
  decl_sites : (string, Ast.span) Hashtbl.t;
  (** ["fn|Iface"] -> the span of that function's [when Iface(..)] bound, so a
      [missing_impl] at a call can say where the requirement comes from *)
  type_map : (Ast.span, ty) Hashtbl.t;
  vault_calls : (Ast.span, (string * March_ast.Vault_dispatch.operation)) Hashtbl.t;
  json_derive_sites : (string * Ast.span) list;
  (** Every `derive Json` this env's check has seen, as (declaring-module-
      qualified type name, derive site).  Carried forward like
      [record_names_snapshot] so a check seeded from the stdlib env still sees
      stdlib's derives when it looks for a short-name collision
      ([check_json_derive_collisions] in typecheck.ml). *)
  record_names_snapshot : (string * record_name option) list;
  (** The display-only record-name index ([Typecheck_types._record_names]) as
      it stood when this env was produced by a check. A check seeded from this
      env reloads the table from it, so the index is per-check, not
      per-process; see [record_names_dump]. *)
  refs : ref_record list ref;
  (** Resolved call/ctor/type references accumulated during checking, for
      `forge search --callers`. Shared (mutable) across all env copies
      derived from the same root, same as [import_tracker]. *)
  current_decl : string ref;
  (** Fully-qualified name ("Mod.fn") of the top-level fn/impl-method whose
      body is currently being checked. Set by [check_fn]; read wherever a
      [ref_record] is recorded so it knows its caller. Empty string before
      the first fn is entered. *)
  scheme_witnesses : (int list, constraint_ list * ty) Hashtbl.t;
  (** A1 (--emit-core-ast v2): every HM scheme instantiated during checking,
      deduped by its quantified-id list -> (constraints, body). Populated at
      the single [instantiate] chokepoint (Poly branch) so user, builtin, and
      stdlib schemes are all uniformly captured. Read by the emitter to
      serialize which schemes were generalized. *)
  inst_witnesses : (Ast.span, int list * ty list) Hashtbl.t;
  (** A1 (--emit-core-ast v2): for every polymorphic use site that supplied a
      [~use_span] to [instantiate] (EVar/EField inference), the scheme's
      quantified-id list paired positionally with the freshly-substituted
      (post-solve, [repr]-resolvable) type-argument vector. Keyed by the
      use-site span so the emitter can look up "how did THIS occurrence
      instantiate its scheme." *)
  interfaces : Ast.interface_def StrMap.t; (** Registered interfaces *)
  sigs       : (string * Ast.sig_def) list;       (** Registered module signatures *)
  mod_needs  : string list;
  (** Capabilities declared via [needs] in the current module scope, as dot-joined paths *)
  mod_need_scopes : (string * string option) list;
  (** Those same declarations paired with their optional PATH SCOPE, from
      [needs IO.FileRead("/etc/app")].  Parallel to [mod_needs], which keeps
      the bare paths every existing consumer reads, so nothing that treats a
      capability as a plain string is disturbed.  [None] means unscoped.
      A capability declared twice contributes one entry per scope, so
      [needs IO.FileRead("/a"), IO.FileRead("/b")] permits both subtrees. *)
  need_scope_stack : (string * string option) list list;
  (** Each enclosing module's OWN [needs] declarations (with their scopes),
      innermost first; the head is the current module's, so far.  A nested
      module's name scope is judged against the nearest one that declares
      the capability ([Typecheck_caps.check_name_scopes]); [mod_need_scopes]
      flattens every level, so a grandchild could widen back past its
      parent to the grandparent's scope. *)
  module_need_scopes : (string * (string * string option) list) list;
  (** [mod_need_scopes] of each checked sub-module, keyed exactly like
      [module_caps] (qualified and short name).  Read by host-scope checking
      (specs/2026-11-09-host-scoped-network-capabilities-design.md), which
      judges each module by its OWN scopes. *)
  module_caps : (string * string list) list;
  (** Capabilities required by checked sub-modules: module name → list of cap paths.
      Populated when a [DMod] is fully checked; used for transitive enforcement.
      Each module contributes an entry under its fully-qualified path (matching
      TIR attribution, which the --cap-strict ceiling joins against) and, when
      that differs, a second one under its bare name (matching `use` paths as
      written, which Check 4 looks up).  Entries from modules nested inside a
      [DMod] propagate outward through it. *)
  protocols  : proto_info StrMap.t; (** Registered session-type protocols *)
  impls      : (ty * Ast.span * string option * (string * ty) list) list StrMap.t;
  (** iface_name → (bare impl head type, decl span, resolved declaring-module of
      the head type — None when unresolved, conditional interface bounds).
      Bounds share the head's type variables and are specialised at use sites.
      Head type stays BARE so
      [discharge_constraints] is unaffected; the module is used ONLY by the
      coherence overlap test. *)
  import_tracker : import_entry list ref;
  (** Accumulated import/alias entries for unused-import warning detection.
      Shared (mutable) across all env copies derived from the same root. *)
  import_idx : import_index;
  (** O(1)-average-lookup index mirroring [import_tracker] -- see
      [import_index] for why [record_use] must not scan [import_tracker]
      directly.  Shared (mutable) across all env copies derived from the
      same root, same as [import_tracker]. *)
  deferred_check4 : (string * string list * string * Ast.span * string list) list ref;
  (** Check-4 imports whose target sibling had not been analysed when the
      importer was checked (mutually importing modules: one is always first).
      Each row is (importer name, importer's declared [needs], imported path
      as written, import span, the names the import had served).  [check_module_needs] queues them and
      [Typecheck_caps.check_deferred_imports] resolves them against the final
      [module_caps] once the whole module run is done.  Shared (mutable)
      across all env copies, same as [import_tracker]. *)
  deferred_unused_needs : (string * string * Ast.span) list ref;
  (** Check-2 "declared but unused" verdicts held back because the module
      also has a deferred Check-4 import (above), whose fail-closed answer
      may require the very [needs] Check 2 would call unused.  Each row is
      (module name, the [needs] path, its declaration span);
      [check_deferred_imports] reports only the ones no deferred import of
      that module requires. *)
  local_fns : unit StrMap.t;
  (** Function names DEFINED by the module currently being checked (set from
      the pass-1 / DMod forward-reference prebind).  A bulk import
      ([import X] / [import X except (...)]) must NOT rebind these bare
      names: the local definition shadows the import.  Without this guard
      the import clobbers the local fn's pass-1 placeholder with the
      imported module's concrete scheme, and check_fn then unifies the
      local definition against the WRONG function's type (manifesting as
      nonsense arity/type errors on the local fn's header). *)
  fn_arities : (int * Ast.span) StrMap.t;
  (** Declared parameter count of functions DEFINED in the current module
      scope (populated alongside [local_fns] in the pass-1 prebind).  March
      has no partial application — calling a known function with the wrong
      number of arguments panics at runtime (and the compiler miscompiles
      under-application into a body call with a garbage argument).  Used to
      reject wrong-arity calls of these functions at the call site. *)
  qual_fn_arities : (int * Ast.span) StrMap.t;
  (** [fn_arities] for the qualified keys a public [DMod] exports
      (`List.map` -> 2), so a qualified call is held to its arity too.
      Populated at the [Ast.DMod] export step from the inner module's
      [fn_arities] and its own [qual_fn_arities] (nested modules).  Never
      cleared by [bind_var]: a qualified name cannot be shadowed by a local.
      Registry-loaded [ExFn] exports carry no arity and are not in it. *)
  param_call_arities : (Ast.span * (string * int option) list) StrMap.t;
  (** Callback call-arity of each parameter of a known function, for the
      check that a function VALUE passed as an argument takes as many
      arguments as the callee applies that parameter to (see
      [Typecheck_callarity]).  Keyed like [fn_arities] (bare, this module's
      own fns) and [qual_fn_arities] (qualified exports); the span is the
      definition's name span, and an entry is only consulted when the
      matching [fn_arities]/[qual_fn_arities] entry has the same span, so a
      shadowing local fn never inherits a stale entry.  [Some m]: every call
      of the parameter in the body (direct, or by passing it on to another
      known function's parameter) supplies [m] arguments. *)
  qual_fn_names : unit StrMap.t;
  (** Qualified ("Mod.name") keys in [vars] that denote a genuine top-level
      function — i.e. a [DFn], an interface method, or a registry [ExFn]
      export — never a [DLet] value/constant. Populated at three sites: the
      [Ast.DMod] export step (mirrors [new_names], restricted to keys
      already known to be functions via [local_fns]/[qual_fn_names] of the
      inner env — so it composes correctly across nested modules),
      [load_module_into_env]'s [ExFn] arm (registry-loaded modules), and
      [prebind_interface_decl] (interface methods, bound as both
      "Iface.method" and "Mod.Iface.method" — a call-syntax reference to
      these bypasses both other sources entirely). Consulted by the
      [Ast.EVar] reference-recording hook so a qualified value reference
      (`Mod.SOME_CONST`) is never recorded as a `` `Call `` reference, while
      a qualified function/interface-method call still is — see [local_fns]
      for the bare-name analogue of this same distinction. *)
  binder_spans : Ast.span StrMap.t;
  (** Where each in-scope variable was bound: its parameter, `let` pattern
      or match-pattern occurrence (D5, diagnostics plan §9). Scope-correct
      because it lives in the immutable env and is set or cleared by every
      [bind_var]/[bind_linear]: a rebinding without a span removes the stale
      entry. [report_mismatch] labels "`x` was bound here as `T`" from it. *)
  pat_spans : (string, Ast.span) Hashtbl.t;
  (** Transient: [infer_pattern] records each [PatVar]'s span here and the
      binding funnel that follows it ([bind_pattern_bindings]) moves the
      entry into [binder_spans]. Keyed by name only, so it is read right
      after the pattern that wrote it and never used for a lookup later. *)
  lambda_arities : (int * Ast.span * Ast.span option) StrMap.t;
  (** Names most recently bound by `let name = fn … -> …` (a lambda LITERAL
      on the right-hand side; see the [Ast.ELet] case of [infer_block]):
      the lambda's parameter count, its span, and, when it is exactly
      `fn _ -> …`, the span of `fn _` so a zero-argument call can offer
      the fix `fn ->`. A lambda's arity is fixed (March has no partial
      application) and the runtime panics on a wrong-arity call
      ("arity mismatch: expected 1 args, got 0"), which the type `a -> T`
      cannot express: the thunk `fn -> e` and the discard `fn _ -> e` both
      unify with `() -> T`. Cleared by [bind_var] like [fn_arities].
      `let g = f` with [f] itself in this map copies [f]'s entry. *)
  fn_aliases : (int * string) StrMap.t;
  (** Names most recently bound by `let name = f`, [f] a function of known
      arity n >= 1 named by value (a module fn, or a qualified export): n and
      [f]'s spelling.  The value is that function's closure, which takes
      exactly n arguments, so a call of [name] and a callback check treat it
      as [f] itself (`let h = add` then `h(1)` was accepted, then panicked
      interpreted / SIGSEGV'd compiled).  Cleared by [bind_var]. *)
  plain_let_names : StringSet.t;
  (** Names most recently bound by a simple, unrestricted `let name = expr`
      (single-variable pattern — see the [Ast.ELet] case of [infer_block]).
      Used ONLY by the [Ast.EApp] handler's zero-arg "calling a non-function
      local value" check (`zf()` where `let zf = answer` — see the
      [noncallable_error] comment there) as a POSITIVE, narrowly-scoped
      signal, deliberately not reusing [fn_arities]'s absence: unlike
      [fn_arities] (name-keyed and cleared by [bind_var] on every rebind,
      including a bulk `import Mod`'s re-binding of an imported function
      under its short name — see [bind_var]'s comment), this field is only
      ever ADDED to at one site, so it can't be accidentally emptied by an
      unrelated rebinding elsewhere in the same threaded env. *)
  proof_caps : (string * string) list;
  (** Proof cap registry: full cap path → declaring module name.
      Populated by [DProofCap] during check_decl; checked by check_module_needs. *)
  always_linear_types : string list;
  (** Set of type constructor names declared with [always_linear type].
      Any binding whose inferred type is [TCon(name, _)] with [name] in this list
      is automatically tracked as linear — no per-site [linear] annotation needed. *)
  current_module : string;
  (** Name of the module currently being typechecked, empty string at top level. *)
  gated_shadowed : StringSet.t;
  (** The [Typecheck_builtins.stdlib_only] names a NON-builtin binding has
      rebound in this scope: a parameter, a `let`, a module-level `fn`, an
      import. A reference to such a name resolves to that binding, not to
      the gated builtin, so the stdlib-only gate ([infer_expr]'s [EVar] arm)
      lets it through. Maintained by [bind_var]/[bind_linear] (the funnels
      every binding takes) and cleared once by [Typecheck_builtins.base_env]
      after it binds the builtins themselves. Tracked explicitly rather than
      by comparing the scheme in scope against [builtin_bindings]: the driver
      Marshals a cached stdlib env, which loses physical identity, and a
      structural compare would mistake a user function of the same name and
      type for the builtin. *)
  cur_fn_public : bool;
  (** True while checking the body of a PUBLIC (fn, not pfn) function — read by
      the proof-cap mint gate. Lambdas inherit it; nested named fns/modules reset
      it via their own check_fn. *)
  cap_qual_prefix : string;
  (** Accumulated dotted-path prefix of enclosing [DMod]s, for keying
      [cap_closures] so it matches TIR's fully-qualified function-name
      convention (see [lib/tir/lower.ml]'s [mod_prefix] accumulation).  Unlike
      [current_module] (which is REPLACED, not accumulated, on entry to each
      nested module — see the [Ast.DMod] branch of [check_decl] — and is used
      elsewhere for unrelated purposes that must not be perturbed),
      [cap_qual_prefix] accumulates across nesting: "" at the entry module,
      then "Lib", then "Lib.Sub", etc., mirroring [prebind_mod_members]'s
      [prefix ^ "." ^ mname.txt] recursion. The entry module's own name is
      NOT included (TIR unwraps the entry module), so this starts empty. *)
  own_records : string list;
  (** Record types whose bare name means the record here: those the module
      being checked declares, plus those of its enclosing modules that no
      nearer module redeclares ([own_records_in], set on entry to every
      module).  A bare name that is both such a record and a variant from
      another module means the record: the flat type namespace let the other
      module's variant hide it ([Typecheck_unify.record_expandable]). *)
  enclosing_package : string;
  (** Top-level module name of the file being checked, set ONCE and never
      overwritten as nested modules are entered.  [current_module] is only the
      bare name inside a nested `mod Sub`, and [cap_qual_prefix] is "" at the
      entry module, so neither answers "which package does this code belong
      to" — which bare-constructor ambiguity needs, so that a package's own
      constructor is not reported ambiguous against an unimported stdlib type. *)
  no_panic_mod : bool;
  (** True when the module currently being checked has `cap no_panic`.
      Set by [check_decl] on [DOpts ["no_panic"]]; read by [check_no_panic_module]. *)
  no_panic_modules : string list;
  (** Names of modules (siblings/imports) that have been verified as [cap no_panic].
      Functions from these modules are treated as safe in [check_no_panic_module]. *)
  nonexhaustive_match_spans : Ast.span list ref;
  (** Spans of every NON-exhaustive [match] discovered by [check_exhaustiveness]
      anywhere in the compilation.  A non-exhaustive match lowers to a runtime
      "no matching clause" panic, so it is a panic surface that
      [check_no_panic_module] must reject — but only for matches nested inside a
      `cap no_panic` module's OWN function bodies (attributed by span
      containment, see [span_within]).  A mutable ref shared (like
      [import_tracker]) across every env copy so all sites append to one list;
      recording here is cheap and never itself an error — the read/attribution
      is gated inside [check_no_panic_module], which only runs for
      `cap no_panic` modules, so a PLAIN module's non-exhaustive match stays a
      Warning and is never promoted to an error. *)
  trusted_linear_body : bool;
  (** True while checking the body of a [@[trusted_linear(v)]] stdlib function
      (the [LinearMap] kernel).  Pattern bindings then take their linearity from
      their own type only, never from a linear scrutinee: the kernel reads its
      map's count, comparator and trie freely, and its moving each value exactly
      once is reviewed, not checked.  Callers of the function are fully
      checked. *)
  linear_ok_ids : (int, unit) Hashtbl.t;
  (** Type-variable ids a generic function has opted in to accepting a linear
      type for, by marking a parameter of that type [linear] or [affine]
      ([fn id(linear x : a) : a]).  Ids survive generalization and are what a
      scheme's quantifier list holds, so this is consulted per instantiation.
      Every other type variable is unrestricted: instantiating it with a linear
      type in a position the function consumes is an error. *)
  linear_generic_uses : (Ast.span, string * int list * ty list * ty * bool) Hashtbl.t;
  (** Every named polymorphic use: the name, the scheme's quantified ids, their
      fresh instantiations, and the scheme body.  Swept once the module is
      solved ([check_linear_instantiations]), when the instantiations are
      known. *)
  actor_init_sigs : (string, (string * ty) list) Hashtbl.t;
  (** Actor name -> its `init(p1 : T1, …)` parameters (D24), recorded by the
      [DActor] arm and read by `spawn(A, …)` and by a supervise block's
      `Child name(args)` spec to check the supplied arguments.  An actor with
      the bare `init { … }` form has the entry [].  Shared hashtable, so every env
      copy sees it. *)
  actor_names : (string, unit) Hashtbl.t;
  (** Every declared actor's name, bare and module-qualified, recorded where
      its name constructor is registered.  `spawn` and a supervise block's
      child line read it to tell an actor from a type's constructor of the
      same spelling.  Shared hashtable, like [actor_init_sigs]. *)
  cap_dicts : (string * string) list;
      (** Capability path -> the DICTIONARY TYPE it declares, as written in the
          `proof cap Live with SessionOps` clause.  A capability absent from
          this list is runtime-erased exactly as every capability was before
          dictionaries existed; [cap_impl]/[cap_dict] on one is an error.
          Populated by [DProofCap] during check_decl, read by the [cap_dict]
          inference arm and by [check_cap_impl_sites]. *)
  cap_dict_decl_sites : (Ast.span * string * string) list ref;
      (** (span, cap path, dictionary type name as written) for every `with`
          clause.  Validated by [check_cap_dict_decls] as a post-checking sweep
          rather than at the declaration, because a `proof cap` may name a
          record type declared LATER in the same module. *)
  cap_impl_sites : (Ast.span * ty * ty * bool * string) list ref;
      (** (span, result type, dictionary-argument type, enclosing fn is public,
          enclosing module) for every [cap_impl] application.  Swept by
          [check_cap_impl_sites].  Deferred for exactly the reason
          [mint_cap_sites] is: the result cap is pinned by LATER unification
          (typically the enclosing fn's return annotation), so the gate cannot
          be decided at the application. *)
  cap_dict_sites : Ast.span list ref;
      (** Every [cap_dict] application.  Not used for any CHECK — the [cap_dict]
          arm resolves at the site — but the driver reads it, together with
          [cap_impl_sites], to refuse a COMPILED build with a proper diagnostic:
          capability dictionaries run interpreted only for now. *)
  mint_cap_sites : (Ast.span * ty * bool * string) list ref;
  (** Every [mint_cap(_)] application site, recorded as
      (span, result_type, cur_fn_public, current_module).  The mint GATE is
      checked by a post-checking sweep ([check_mint_cap_sites]): the result
      type is pinned by later unification (so it can only be inspected after the
      whole compilation is checked), while the enclosing-fn/module CONTEXT
      ([cur_fn_public], [current_module]) must be captured HERE because it is
      per-site and unavailable at sweep time.  A [mint_cap] typechecks iff its
      pinned result is [Cap(P)] with [P] a proof cap whose declaring module is
      [current_module] AND [cur_fn_public]; a proof cap from another module, a
      private fn, or a non-proof (IO) target is rejected. *)
  node_send_sites : (Ast.span * string * ty) list ref;
  (** Every typed-send application site -- `Node.send(peer, to, msg)` and
      `Node.enqueue(q, to, msg, policy)` -- as (span, the callee's name, the
      INSTANTIATED arrow type of the callee; the message is the third
      parameter of both).  Swept after checking by
      [Typecheck_caps.check_node_send_sites]: the message argument's type
      must have a `derive Json` codec (a `JsonTo` impl), and the resolved type
      name is recorded in [March_ast.Json_dispatch] so both backends can
      rewrite the call to `Node.send_tagged` / `Node.enqueue_tagged` with the
      compiler-minted tag.
      Deferred for the same reason as [json_cap_sites]: the argument is often
      a bare var at the call and is pinned by LATER unification. *)
  json_codecs : ty list ref;
  (** The head type of every `JsonTo` impl checked so far -- i.e. every type
      that has `derive Json` -- across NESTED modules too.  [env.impls] is
      per-module scope (a nested module's impls are not exported to its
      parent), but a derived codec is a module-wide fact for both backends
      (a global impl table, a global mangled symbol), and
      [check_node_send_sites] runs on the outermost env.  A shared ref, like
      [node_send_sites], so every env copy sees one list. *)
  json_cap_sites : (Ast.span * ty * string) list ref;
  (** Every [to_json] / [from_json] / [from_json_events] application site,
      recorded as (span, the INSTANTIATED arrow type of the builtin, builtin
      name).  Swept after checking by [check_json_cap_sites], which rejects a
      capability in the encoded argument or the decoded result — capability
      unforgeability, R3.

      These three are the only builtins typed [poly2 (fun a b -> TArrow (a,
      b))] (see the binding block below), i.e. the only ones whose type places
      no constraint whatsoever on what they produce.  Nothing in [from_json]'s
      signature stops it returning [Cap(IO)].

      Why the arrow and not just the result: [to_json] is checked on its
      ARGUMENT (encoding a capability manufactures the wire value a decoder
      would consume) while the [from_json] family is checked on its RESULT.
      Recording the instantiated arrow captures both in one value, and its two
      vars are unified in place by [infer_app], so the arrow read at sweep
      time carries the solved argument and result.

      Why a deferred sweep rather than an inline check — this is the whole
      reason the mechanism exists: the result var is routinely NOT pinned at
      the application site.  In [let x = from_json(s)] followed by
      [consume(x)], it is the LATER call that unifies [x] with
      [Cap(P)].  An inline check reads an unsolved [TVar], reports nothing,
      and still passes every test that writes the annotation inline.  Same
      trap as [mint_cap_sites] above; see
      [specs/lang/types/reject/t143_cap_from_json_deferred_zonk.march], which
      exists specifically to fail if this is ever made eager. *)
  pure_mod : bool;
  (** True when the module currently being checked has `cap pure`.
      Set by [check_decl] on [DOpts ["pure"]]; read by [check_pure_module]. *)
  no_extern_mod : bool;
  (** True when the module currently being checked has `cap no_extern`.
      Set by [check_decl] on [DOpts ["no_extern"]]; read by [check_no_extern_module]. *)
  deterministic_mod : bool;
  (** True when the module currently being checked has `cap deterministic`.
      Set by [check_decl] on [DOpts ["deterministic"]]; read by [check_deterministic_module]. *)
  cap_closures : (string, string list) Hashtbl.t;
  (** Per-function inferred IO-capability closure: fully-qualified function
      name ("Mod.fn") → normalized list of cap paths that function requires,
      as computed by [check_module_needs] (declared [needs] in scope, Cap-typed
      signatures, body-scanned builtin calls, extern-implied caps, and
      transitively-imported module needs). Mutated in place (shared across all
      [env] copies derived from the same root, like [type_map]) so it survives
      threading through [check_decl]'s per-declaration env folds. Read via
      [fn_capability_closures]; a later hot-deploy manifest task consumes this. *)
  own_cap_closures : (string, string list) Hashtbl.t;
  (** Per-function OWN inferred IO-capability closure: fully-qualified function
      name ("Mod.fn") -> normalized list of cap paths that function's own
      signature/body/extern usage requires, WITHOUT the [module_wide_caps]
      merge that [cap_closures] performs. Accumulated across the multiple
      [record_fn_caps] call sites per function (sig + body + extern) exactly
      like [cap_closures], just without folding in the module-level [needs].
      This is the projection the migrate_state IO-free check needs: a
      [migrate_state] function living in an actor module that declares
      [needs IO.Console] for its *handlers* must not be falsely flagged just
      because the module-wide merge would attribute that cap to it too.
      Read via [fn_own_capability_closures]. *)
  body_cap_closures : (string, string list) Hashtbl.t;
  (** Per-function DIRECT BODY capability set: fully-qualified function name
      -> the caps its own body reaches by calling BUILTINS directly, WITHOUT
      signature caps and WITHOUT the transitive/module-wide merges the other
      two tables carry. This is the seed the `--check`-side capability ceiling
      ([check_stdlib_mediated_ceiling]) needs: a `Cap(X)` parameter is not a
      body USE (it is handled by Check 1/4), so folding sig caps in here would
      reintroduce the `Cap(IO)`-signature false positive that
      specs/progress/2026-08-08-ceiling-signature-only-fixed.md closed on the
      `--compile` side. Recorded at the BODY-scan call sites only (never the
      sig_caps site), keyed exactly like [cap_closures]. *)
  stdlib_fns : (string, unit) Hashtbl.t;
  (** The set of fully-qualified function names whose declaration is
      stdlib-spanned (via [span_is_stdlib]) — i.e. the TRANSPARENT set for the
      ceiling: a stdlib wrapper's body caps roll up to the user module that
      calls it, exactly as [March_tir.Cap_attrib]'s [~transparent] does on the
      `--compile` side. Keyed like [cap_closures]. *)
  net_dest_params : (string, int) Hashtbl.t;
  (** Every function marked `@[net_dest(p)]`, keyed like [cap_closures]
      (`HttpClient.get`), mapped to the index of parameter [p]: the argument
      that carries the destination URL.  Filled where a [DFn]'s capabilities
      are recorded; read by [Scoped_literal_check] and [Capture], so a newly
      annotated entry point is covered without a hand-kept list.  Shared by
      every copy of the env, like [stdlib_fns]. *)
  deprecated_fns : (Typecheck_types.scheme * Ast.span * string) list ref;
  (** Every function carrying [@[deprecated("message")]] that a module exports:
      the scheme the export step bound, the span of the declaring module, and
      the message.  [EVar] warns ([Code.deprecated]) when the scheme a name
      resolves to IS one of these (physical equality, so a qualified name, an
      imported one and an alias all match, and a user's own function of the
      same name never does) and the reference lies outside the declaring
      module's span.  A list, not a table: a program has a handful of these,
      and the common case is the empty list. *)
  stdlib_internal_actors : (string, string) Hashtbl.t;
  (** `@[stdlib_internal]` stdlib actors (ocap phase 2b): the [ci_type] of the
      actor's name constructor (its name) and of its message constructors
      ([actor_msg_type_name]), mapped to the actor's name for the error. A
      constructor of one of these types may be built only where
      [span_may_name_internal] holds, so user code can neither spawn the actor
      nor send it a message. *)
  stdlib_internal_fns : (string, string * Typecheck_types.scheme * string option) Hashtbl.t;
  (** Qualified name ([Mod.f]) of every stdlib function carrying
      [@[stdlib_internal]], mapped to the module the error points users at and the scheme the export step
      bound to that name. The gate fires only for a name whose resolved scheme IS
      (physically) that one, so a user module of the same name never matches.
      Filled when a stdlib [DMod]'s [DFn]s are checked; read by the stdlib-only
      gate in [infer_expr]'s [EVar] arm. Shared by every copy of the env, like
      [stdlib_fns]. *)
  ceiling_extra_roots : (string, unit) Hashtbl.t;
  (** Function-name keys that are ALWAYS-reachable ceiling roots regardless of
      whether the program has a `main` — mirroring the unconditional roots
      [March_tir.Dce.root_names] keeps: module-level [let] bindings (lowered
      into the always-run `__march_setup__`, so their side effects cannot be
      skipped) and `_migrate_state` functions. Without seeding the ceiling's
      reachability walk with these, a module-level `let` reaching a
      stdlib-mediated capability would be pruned as "unreachable from main" and
      the ceiling would miss it — a violation `--compile` still catches. *)
  fn_scopes : (string, string) Hashtbl.t;
  (** Module scope ("Mod.Sub", or "" for the entry module) of each capability
      key whose scope is NOT the part before its last ['.']: an impl method
      ([<scope>.<Iface>$<Ty>.<m>]) or interface default body.  Read through
      [Cap_rows.ref_prefix] by every reference resolver; without it a nested
      module's impl was charged nothing for its local helpers. *)
  fn_refs : (string, string list) Hashtbl.t;
  (** Per-function REFERENCE edges: fully-qualified function name ("Mod.fn",
      or the BARE name for a top-level function of the entry module — the same
      key convention as [cap_closures]) -> every name its body references.

      Collected with [free_vars_expr], NOT with [March_ast.Calls]: a function
      passed as a VALUE ([map(xs, helper)]) is a real capability edge and a
      calls-only walk misses it entirely, which is fail-open. Mutated in place
      like [cap_closures], so it survives the per-declaration env folds.

      Recorded at exactly the [record_fn_caps] call sites, so a key here is a
      key there. Consumed only by [fn_transitive_capability_closures]. *)
  fn_row_bodies : (string, (string list * Ast.expr) list) Hashtbl.t;
  (** R1 stage C: per-function ROW seeds, keyed exactly like [fn_refs] and
      recorded at exactly the [record_fn_refs] call sites.  Where [fn_refs]
      answers "what does this function reference", a seed answers the two
      questions a PER-FUNCTION grant needs and a whole-program grant did not:
      which of its own parameters it invokes (the conditional, effect-
      polymorphic part of its row) and whether it invokes a value whose
      creation site cannot be traced (the part no caller can discharge).

      Purely additive: with an empty table [Cap_rows.solve] reproduces the
      pre-stage-C flat closure exactly, which is why
      [fn_transitive_capability_closures_tbl] can be its caps projection
      rather than a second implementation.  See
      [specs/2026-08-10-r1-stage-c-effect-rows-design.md]. *)
  role_grants : (string * string, string list * Ast.span) Hashtbl.t;
  (** `role R needs ...` lines of every checked `protocol`, keyed by
      (protocol, role) → (the declared capability paths, in declaration
      order; the line's span).  Recorded by [check_decl]'s [DProtocol] arm
      once the line has passed its own checks (a real role, a known
      capability, before any message step); read by [check_role_grants],
      which bounds each role's bodies by it the way [check_main_grant] bounds
      the program by `main`'s request.  Shared (mutated in
      place) across every env copy, like the closure tables above. *)
  fn_grant_points : (string, string list * Ast.span) Hashtbl.t;
  (** Functions whose signature carries a concrete [Cap(P)] parameter —
      qualified name → (the concrete capability paths their PARAMETERS grant,
      the span to report against).  Recorded by [check_module_needs] (which
      already owns the [cap_qname] convention and already runs for nested
      modules).

      R1 stage C (2026-08-10) once consumed this at the end of
      [check_module_core] to make every [Cap(P)]-parameter function its own
      grant-discharge point.  That check ([check_fn_grants]) was REMOVED
      2026-08-13: it made any capability parameter a ceiling over everything
      the function transitively reached, forcing every caller to thread
      capabilities the module-scoped design does not require.  This table is
      still populated — Task 8 reads it to attribute a whole-program grant
      violation to the user's call chain — but nothing currently checks it.
      [main] is excluded regardless — [check_main_grant] owns it. *)
  scoped_params : (string, int list) Hashtbl.t;
  (** Functions with a `scoped` callback parameter (`body : scoped
      File.Handle -> r`, ocap phase 8b): qualified name (the [cap_qname]
      convention, as [fn_refs]) to the 0-based indices of those parameters.
      The capture pass gives each use of such a function a tracked name. *)
  fn_bound_points : (string, fn_bound) Hashtbl.t;
  (** Functions declaring a per-function capability bound
      ([fn f(x) needs IO.Console do]) or inheriting one from an interface
      method — qualified name (the [cap_qname] convention) → [fn_bound].
      Recorded by [check_module_needs]; read by [check_fn_bounds], which holds
      each function's row under its bound.  Shared (mutated in place) across
      every env copy.  See specs/plans/2026-11-01-per-function-needs-bounds.md. *)
  restrict_owners : (string, restrict_owner) Hashtbl.t;
  (** Each literal `restrict` block's own reach, keyed like its entry in
      [fn_bound_points] ([<fn>$restrict@<line>:<col>]).  Recorded by
      [check_module_needs]; read by [check_fn_bounds]. *)
  grant_owners : (string, grant_owner) Hashtbl.t;
  (** Each dependency grant's reach, keyed like its bound point
      ([<pkg>$grant]).  Empty without a grants file. *)
  grant_module_pkgs : (string, string) Hashtbl.t;
  (** Under a grants file: each module (its capability-key prefix, e.g.
      ["Weather.Telemetry"]) whose file lies in a granted package, to that
      package.  Recorded by [check_module_needs]; a key belongs to the
      package of its longest dotted prefix found here.  Empty without a
      grants file. *)
  module_scopes : (string, string list * (string * string) list) Hashtbl.t;
  (** Each module's (capability-key prefix, [""] for the entry module)
      imported module paths and its aliases (short name, module path),
      recorded by [check_module_needs] for every module.  The capability
      rows ([Cap_rows.resolve_ref ~mods]) resolve a reference spelled
      through an `import` or an `alias` with it, so a call written
      `import Shout` then `log(..)` charges what `Shout.log` reaches. *)
  edge_module_roots : (string, string) Hashtbl.t;
  (** Under nested grants: each module (capability-key prefix) whose file
      lies in a package named by a grant or a nested grant, to that
      package's library root ([Dep_grants.owner_of_file]).  Empty without
      nested grants. *)
  entry_file : string;
  (** The entry module's source file, [""] when it has none: what tells the
      entry's own nested modules from the modules loaded beside it. *)
  entry_fns : (string * scheme option * (int * Ast.span) option) list;
  (** The entry module's top-level functions, each with what its bare name
      meant before pass 1 bound it.  A module from another file is checked
      with those meanings ([Typecheck.without_entry_fns]): the entry's `f` is
      `App.f` there, as any other module's is. *)
  local_mods : string list StrMap.t;
  (** In-file nested modules → their PRIVATE value/function member names.
      Populated by the [Ast.DMod] export step.  A same-file qualified reference
      to a private member (e.g. `A.secret` where `secret` is a [pfn]) never gets
      an "A.secret" key in [vars] (only public members are exported), so the
      registry-based [qualified_error_msg] would misreport "Unknown module `A`"
      for a module that plainly exists in this file.  This lets that path
      recognize the member is merely private and emit the accurate
      "Function `secret` is private to module `A`." instead. *)
  offer_conts : (session_ty ref * (string * session_ty) list) list ref;
  (** Session-type OFFER continuation registry (F5 path-dependent refinement).
      Every [Chan.offer(ch)] registers the (physical) session ref it hands back
      alongside that offer's full label→continuation map.  Because the returned
      channel and the returned label atom come from the SAME offer, a later
      `match <label> do :L -> ... end` can refine the channel — whose session
      ref is registered here — to [branches[L]] for the duration of the `:L`
      arm, instead of always typing it at the FIRST branch's continuation (the
      old conservative-but-unsound-for-multi-branch approximation).  A shared
      mutable ref (like [nonexhaustive_match_spans]) so the registration made
      deep inside [infer_expr]'s [Chan.offer] arm is visible to [infer_block]'s
      let-destructuring, which builds the label→ref linkage in [offer_labels]. *)
  offer_labels : (string * (session_ty ref * (string * session_ty) list)) list;
  (** Label-variable → (offer channel's session ref, branches) linkage.
      Populated by [infer_block] when a `let (lbl, ch) = Chan.offer(...)`
      destructures an offer result: [ch]'s session ref is looked up in
      [offer_conts] and bound here under [lbl]'s name.  Read by the `match`
      typing ([infer_match] / the [check_expr] EMatch arm): when the scrutinee
      is such a [lbl] and an arm matches label `:L`, the shared ref is
      transiently set to [branches[L]] while that arm body is checked. *)
}

let make_env errors type_map = {
  in_symbolic_predicate = false;
  in_logical_predicate = false;
  in_proof_hints = false;
  vars = StrMap.empty; types = StrMap.empty; ctors = StrMap.empty; records = StrMap.empty;
  ty_aliases = StrMap.empty;
  level = 0; lin = [];
  errors; pending_constraints = ref []; pending_fields = ref []; decl_sites = Hashtbl.create 16; type_map; vault_calls = Hashtbl.create 64; record_names_snapshot = []; json_derive_sites = [];
  refs = ref []; current_decl = ref "";
  scheme_witnesses = Hashtbl.create 64;
  inst_witnesses = Hashtbl.create 256;
  interfaces = StrMap.empty; sigs = [];
  mod_needs = []; mod_need_scopes = []; need_scope_stack = []; module_need_scopes = []; module_caps = []; protocols = StrMap.empty; impls = StrMap.empty;
  import_tracker = ref [];
  import_idx = make_import_index ();
  deferred_check4 = ref [];
  deferred_unused_needs = ref [];
  local_fns = StrMap.empty;
  fn_arities = StrMap.empty;
  qual_fn_arities = StrMap.empty;
  param_call_arities = StrMap.empty;
  qual_fn_names = StrMap.empty;
  plain_let_names = StringSet.empty;
  binder_spans = StrMap.empty;
  pat_spans = Hashtbl.create 16;
  lambda_arities = StrMap.empty;
  fn_aliases = StrMap.empty;
  proof_caps = [];
  (* "RingBuf" is seeded here so the builtin type is tracked as linear with
     no declaring module (Part C, Phase C2 of
     specs/plans/2026-09-25-send-data-race-freedom-plan.md; design spec
     section 3.2): is_linear_ty / field_linearity consult
     resolves_always_linear on any bare TCon, so a RingBuf binding, record
     field or actor-state field is Linear with no `linear` keyword at any use
     site, and the shadow rule only fires when the current module declares
     its own RingBuf. *)
  (* The reply channel and a call request are linear wherever they appear
     (specs/2026-12-15-typed-actor-call-design.md). Only the qualified names:
     a bare `Request` (Http.Request) stays unrestricted. *)
  always_linear_types = ["RingBuf"; "Actor.Reply"; "Actor.Request"];
  current_module = "";
  gated_shadowed = StringSet.empty;
  cur_fn_public = false;
  cap_qual_prefix = "";
  own_records = [];
  enclosing_package = "";
  no_panic_mod = false;
  no_panic_modules = [];
  nonexhaustive_match_spans = ref [];
  trusted_linear_body = false;
  linear_ok_ids = Hashtbl.create 16;
  linear_generic_uses = Hashtbl.create 256;
  actor_init_sigs = Hashtbl.create 16;
  actor_names = Hashtbl.create 16;
  cap_dicts = [];
  cap_dict_decl_sites = ref [];
  cap_impl_sites = ref [];
  cap_dict_sites = ref [];
  mint_cap_sites = ref [];
  json_cap_sites = ref [];
  node_send_sites = ref [];
  json_codecs = ref [];
  pure_mod = false;
  no_extern_mod = false;
  deterministic_mod = false;
  cap_closures = Hashtbl.create 64;
  own_cap_closures = Hashtbl.create 64;
  body_cap_closures = Hashtbl.create 64;
  stdlib_fns = Hashtbl.create 64;
  net_dest_params = Hashtbl.create 16;
  deprecated_fns = ref [];
  stdlib_internal_actors = Hashtbl.create 8;
  stdlib_internal_fns = Hashtbl.create 8;
  ceiling_extra_roots = Hashtbl.create 16;
  fn_scopes = Hashtbl.create 16;
  fn_refs = Hashtbl.create 64;
  fn_row_bodies = Hashtbl.create 64;
  role_grants = Hashtbl.create 8;
  fn_grant_points = Hashtbl.create 16;
  scoped_params = Hashtbl.create 4;
  fn_bound_points = Hashtbl.create 16;
  restrict_owners = Hashtbl.create 4;
  grant_owners = Hashtbl.create 1;
  grant_module_pkgs = Hashtbl.create 1;
  module_scopes = Hashtbl.create 16;
  edge_module_roots = Hashtbl.create 1;
  entry_file = "";
  entry_fns = [];
  local_mods = StrMap.empty;
  offer_conts = ref [];
  offer_labels = [];
}

(** Generation of the four tables [Cap_rows.solve] reads for the transitive
    capability closure: [fn_scopes], [module_scopes], [own_cap_closures] and
    [fn_refs].  Every write to one of them goes through [cap_tbl_replace] or
    [cap_tbl_remove], which bump it.  [Typecheck_caps.check_module_needs]
    memoizes the closure solve on (the four tables' identity, this
    generation): pass 2 checks modules one at a time and the tables grow as
    it goes, so a module checked later must see a solve that includes the
    functions the earlier modules recorded.  A direct [Hashtbl.replace] on
    one of these tables would leave the memo stale and drop capabilities
    (fail-open); use the helpers.  Global, not per env: the tables are shared
    by every copy of an env, and a counter that only goes up is safe to share
    across envs (a bump for an unrelated env only costs a re-solve). *)
let cap_solve_generation : int ref = ref 0

let cap_tbl_replace (tbl : ('k, 'v) Hashtbl.t) (k : 'k) (v : 'v) : unit =
  incr cap_solve_generation;
  Hashtbl.replace tbl k v

let cap_tbl_remove (tbl : ('k, 'v) Hashtbl.t) (k : 'k) : unit =
  incr cap_solve_generation;
  Hashtbl.remove tbl k

let enter_level env = { env with level = env.level + 1 }
let leave_level env = { env with level = env.level - 1 }

(** Run [f] with [env.current_decl] temporarily blanked to "" — for
    [surface_ty] calls that check a type with NO enclosing function (an
    interface method signature, an impl header/when-constraint type): without
    this, [env.current_decl] is left over from whatever [DFn] happened to be
    checked immediately before in module order (it is set only by [check_fn]
    and never reset — see [current_decl]'s doc comment), so a qualified
    `TyCon` reference recorded there would be silently misattributed to an
    unrelated function.  The [`TyCon] hook in [surface_ty] skips recording
    entirely when [caller = ""], so blanking here means "don't record a
    reference for this callerless type position" rather than emitting a
    deliberately-empty [caller].  [current_decl] is a mutable ref shared
    across all [env] copies (like [import_tracker]), so this must restore the
    prior value afterward — including when [f] raises — rather than leaving
    it blanked for whatever is checked next. *)
let with_no_caller (env : env) (f : unit -> 'a) : 'a =
  let saved = !(env.current_decl) in
  env.current_decl := "";
  Fun.protect ~finally:(fun () -> env.current_decl := saved) f

(** Is [s] an [offer] continuation still awaiting per-arm refinement?  That
    is a session STATE, [SOfferPending] (2026-09-17; it was a side table of
    refs, [env.offer_unrefined], compared by physical identity): the state
    travels with the ref through unification, annotations and function
    boundaries, and [with_offer_refinement] replaces it with one branch for
    the duration of a refined `match` arm. *)
let session_pending = function SOfferPending _ -> true | _ -> false

(** Depth of enclosing `match` arms that are a CATCH-ALL over an offer label
    (`_ ->` / a variable pattern, where [with_offer_refinement] cannot refine
    because the arm names no label).  Non-zero means the user did write a
    `match`, so the bare "match the label first" advice would read as wrong —
    the diagnostic appends the real explanation instead (a catch-all does not
    identify WHICH branch the peer chose).  A global counter rather than an
    [env] field because [env] is copied by every binding construct while this
    must track dynamic nesting of the checking recursion. *)
let offer_catchall_depth = ref 0

(** The shared body of the "unrefined `Chan.offer` continuation" diagnostic.
    [lead] names what is being attempted ("Chan.recv", "This channel"). *)
let offer_unrefined_message lead =
  Printf.sprintf
    "%s came from `Chan.offer`, and the protocol's branches \
     continue differently, so I don't know which one the peer chose.\n\
     Match on the label first — `match lbl do :ok -> ... :err -> ... end` — \
     and use the channel inside each arm.%s"
    lead
    (if !offer_catchall_depth > 0 then
       "\nA `_` catch-all arm is not enough: it does not identify which branch \
        the peer chose, so every label needs its own arm."
     else "")

(** Value restriction for capability-producer applications.  Lower every
    [Unbound] TVar reachable in [ty] to level 0 IN PLACE, so [generalize]
    (which quantifies vars at [l > level] for any [level >= 0]) can NEVER
    quantify them.  The result type of a [mint_cap] application is
    expansive (a function call) and must not be let-generalized: if
    [let x = mint_cap()] generalized [x] to [∀a. Cap(a)], each use would
    instantiate a FRESH [a] pinned to that use's type while the compiler's
    single recorded result node stayed an unbound quantified var — defeating the
    post-checking proof-cap sweep and REOPENING the forge in every let-/generic-
    flow position (a value narrowed once and reused as different caps).  Pinning
    the result to a single monomorphic var makes the use-site's type flow back to
    the recorded node, so the sweep sees the concrete cap.  Consequence: a single
    [mint_cap] value used at two DIFFERENT cap types no longer
    typechecks (the one var can't unify with both) — that pattern is not
    least-privilege threading and does not occur in real code. *)
let rec demote_to_monomorphic (t : ty) : unit =
  match t with
  | TVar r ->
    (match !r with
     | Unbound (id, l) -> if l > 0 then r := Unbound (id, 0)
     | Link t'         -> demote_to_monomorphic t')
  | TCon   (_, args)    -> List.iter demote_to_monomorphic args
  | TArrow (a, b)       -> demote_to_monomorphic a; demote_to_monomorphic b
  | TTuple ts           -> List.iter demote_to_monomorphic ts
  | TRecord flds        -> List.iter (fun (_, t) -> demote_to_monomorphic t) flds
  | TLin   (_, t)       -> demote_to_monomorphic t
  | TNatOp (_, a, b)    -> demote_to_monomorphic a; demote_to_monomorphic b
  | TChan  _            -> ()
  | TRefine (base, _, _) -> demote_to_monomorphic base
  | TNat _ | TError     -> ()

(** Value restriction for Vault table handles — the phantom value parameter of
    [Vault(v)] (see [builtin_types]) is only worth anything if it cannot be
    re-instantiated at every use.

    A Vault table is a process-global mutable cell reached through a handle, so
    it is exactly ML's [ref []] case: [let t = Vault.new("t")] is an
    APPLICATION, not a syntactic value, and generalizing its [v] to [∀v.
    Vault(v)] would let [Vault.set(t, "k", 42)] instantiate [v := Int] and
    [Vault.get(t, "k")] instantiate [v := Pid(_)] independently — reproducing
    the erasure the phantom parameter exists to remove.  Demoting every var
    that occurs UNDER a [Vault] constructor to level 0 pins the handle's
    element type at its binding site, so the first write and every later read
    unify against one [v].

    Applied at the three generalization sites where a handle can be bound
    without the user saying what it holds: block [let] and top-level [let] with
    no annotation, and a [fn] with no return annotation. An explicit generic
    signature can describe a family of typed handles. Named Vault operations
    still require the concrete element type at their use site and check it
    against the registered table.

    Scoped to [Vault] on purpose: no type that does not mention [Vault]
    anywhere changes generalization behaviour by one variable. *)
let rec demote_vault_handle_vars_with (demote : ty -> unit) (t : ty) : unit =
  let go = demote_vault_handle_vars_with demote in
  match t with
  | TCon ("Vault", args) -> List.iter demote args
  | TVar r ->
    (match !r with
     | Link t'   -> go t'
     | Unbound _ -> ())
  | TCon   (_, args)    -> List.iter go args
  | TArrow (a, b)       -> go a; go b
  | TTuple ts           -> List.iter go ts
  | TRecord flds        -> List.iter (fun (_, t) -> go t) flds
  | TLin   (_, t)       -> go t
  | TNatOp (_, a, b)    -> go a; go b
  | TChan  _            -> ()
  | TRefine (base, _, _) -> go base
  | TNat _ | TError     -> ()

let demote_vault_handle_vars (t : ty) : unit =
  demote_vault_handle_vars_with demote_to_monomorphic t

(** Lower every unbound var in [t] to at most [lvl]. *)
let rec demote_to_level (lvl : int) (t : ty) : unit =
  let go = demote_to_level lvl in
  match t with
  | TVar r ->
    (match !r with
     | Unbound (id, l) -> if l > lvl then r := Unbound (id, lvl)
     | Link t'         -> go t')
  | TCon   (_, args)    -> List.iter go args
  | TArrow (a, b)       -> go a; go b
  | TTuple ts           -> List.iter go ts
  | TRecord flds        -> List.iter (fun (_, t) -> go t) flds
  | TLin   (_, t)       -> go t
  | TNatOp (_, a, b)    -> go a; go b
  | TChan  _            -> ()
  | TRefine (base, _, _) -> go base
  | TNat _ | TError     -> ()

(** One frame per [check_fn] in progress: the level of the fn's body (its
    generalization threshold + 1) and the types of the unannotated block
    [let]s in that body that hold a Vault handle.

    The block-[let] Vault value restriction used to demote a handle's element
    type straight to level 0, i.e. pin it for the WHOLE program.  That is right
    for a variable only the body can name, but wrong for one the enclosing
    function's parameters name: in
    [fn keep(mk : () -> Pid(a)) do let t = Vault.new("x") ... Vault.set(t, "h", mk()) end]
    the handle's element type IS [Pid(a)], and pinning it made [a] itself
    monomorphic, so the first caller fixed [a] for every other caller.

    So a block [let] demotes the handle's vars only to the enclosing fn's body
    level (no [let] or local fn inside the body generalizes them, so every use
    in one call still shares one element type), and [settle_vault_pins] at the
    fn's own generalization demotes to level 0 only the vars that no parameter
    type mentions.  A var a parameter mentions is chosen by each caller through
    its arguments; one only the body or the return type mentions
    ([fn g() : Option(b) do Vault.get(Vault.open("x"), "k") end]) stays pinned,
    as before. *)
let vault_pin_frames : (int * ty list ref) list ref = ref []

(** The block-[let] Vault value restriction; see [vault_pin_frames]. *)
let demote_block_vault_handle_vars (t : ty) : unit =
  match !vault_pin_frames with
  | (lvl, acc) :: _ ->
    demote_vault_handle_vars_with (demote_to_level lvl) t;
    acc := t :: !acc
  | [] -> demote_vault_handle_vars t

(** Run [f] with a fresh pin frame at body level [lvl]; [f] receives the
    frame's [settle] function, to call (with the parameter types) just before
    the fn generalizes. *)
let with_vault_pin_frame (lvl : int) (f : (ty list -> unit) -> 'a) : 'a =
  let acc = ref [] in
  let saved = !vault_pin_frames in
  vault_pin_frames := (lvl, acc) :: saved;
  let settle (param_tys : ty list) =
    let param_ids = Hashtbl.create 8 in
    let rec collect t =
      match t with
      | TVar r ->
        (match !r with
         | Unbound (id, _) -> Hashtbl.replace param_ids id ()
         | Link t' -> collect t')
      | TCon (_, args) | TTuple args -> List.iter collect args
      | TArrow (a, b) | TNatOp (_, a, b) -> collect a; collect b
      | TRecord flds -> List.iter (fun (_, t) -> collect t) flds
      | TLin (_, t) | TRefine (t, _, _) -> collect t
      | TChan _ | TNat _ | TError -> ()
    in
    List.iter collect param_tys;
    let rec pin t =
      match t with
      | TVar r ->
        (match !r with
         | Unbound (id, l) ->
           if l > 0 && not (Hashtbl.mem param_ids id) then r := Unbound (id, 0)
         | Link t' -> pin t')
      | TCon (_, args) | TTuple args -> List.iter pin args
      | TArrow (a, b) | TNatOp (_, a, b) -> pin a; pin b
      | TRecord flds -> List.iter (fun (_, t) -> pin t) flds
      | TLin (_, t) | TRefine (t, _, _) -> pin t
      | TChan _ | TNat _ | TError -> ()
    in
    List.iter (demote_vault_handle_vars_with pin) !acc
  in
  Fun.protect ~finally:(fun () -> vault_pin_frames := saved)
    (fun () -> f settle)

(** True when the compiler was invoked with [--test] (the test-runner build).

    Read by [check_cap_impl_sites]: an IO capability has no declaring module —
    IO caps are compiler-owned and rooted at [main]'s grant — so the
    declaring-module rule that gates a dictionary on a proof cap has nothing to
    bind to.  Supplying a mock implementation for one is admitted only in a
    test build.  This is a BUILD-MODE gate, not a type-level one, and it is
    weaker in kind than the declaring-module rule: `forge publish` must refuse
    an artifact built with [--test], or a library can ship its own mock. *)
let test_build = ref false

let lookup_var  name env = StrMap.find_opt name env.vars
let lookup_type name env = StrMap.find_opt name env.types

(** [types] with the type declared as [name] registered at [arity]: under its
    bare name and, when it has one, its nominal identity
    ([Typecheck_nominal.decl_identity]).  A user variant named like a base
    type ([Typecheck_nominal.shadows_base]: a top-level or nested `type List`,
    `type Result`) is registered under its identity only.  The bare name stays
    the base type's: every reference the lexical rule does not send to the
    user's declaration (a builtin signature, a lazily loaded stdlib module, an
    enclosing module that declares no such type) means the base type, and
    letting the declaration claim the bare key gave each of those the user's
    arity ("`List` expects 0 type argument(s) but got 1").  A base name with
    no bare entry to keep (a reserved handle name such as `Process`) is
    registered bare as before. *)
let add_decl_type (name : March_ast.Ast.name) (arity : int) (types : int StrMap.t)
  : int StrMap.t =
  let short = name.March_ast.Ast.txt in
  let id = Typecheck_nominal.decl_identity name in
  let types =
    if id <> short && Typecheck_nominal.shadows_base id && StrMap.mem short types
    then types
    else StrMap.add short arity types in
  if id = short then types else StrMap.add id arity types

(** The keys of [Typecheck_builtins.builtin_types], installed by that module
    when it loads (it depends on this one).  Read by [canon_type_name]. *)
let builtin_type_keys : (string, unit) Hashtbl.t = Hashtbl.create 64

(** The canonical spelling of a type-constructor name that denotes a type of
    [arity] parameters.  March has a single global type namespace: a type
    declared inside a module has its BARE name as its identity, so a qualified
    `Mod.T` collapses to `T` whenever `T` is a type of the same arity in scope
    (otherwise the name is returned unchanged).  Shared by [surface_ty] (a
    written annotation) and [canon_qualified_tcons] (a builtin signature typed
    in OCaml), so the two routes can never disagree about a type's identity.

    Two exceptions (ocap phase 2), both so that a builtin type keeps its own
   identity:
   - a qualified name that is itself a builtin type is never rewritten:
     `IO.Process` is the capability, not the handle type `Process`, and
     `File.Handle` is not a user's bare `Handle`;
   - a qualified name is never rewritten INTO a reserved builtin name
     ([Typecheck_nominal.reserved_builtin_names], the handle types, which no
     declaration may own): a user's `App.Socket` that is not a nominal
     identity names no type at all, rather than the handle box. *)
let canon_type_name env name arity =
  if Typecheck_nominal.is_identity name || Typecheck_nominal.is_record_identity name then name else
  if Hashtbl.mem builtin_type_keys name then name else
  match String.rindex_opt name '.' with
  | Some i ->
    let bare = String.sub name (i + 1) (String.length name - i - 1) in
    if Typecheck_nominal.is_reserved bare then name else
    (match lookup_type bare env with Some a when a = arity -> bare | _ -> name)
  | None -> name

(** [ty] with every qualified [TCon] name put through [canon_type_name].  A
    builtin's signature is a hand-built [ty], never a surface annotation, so it
    bypasses [surface_ty]; and it is bound in [base_env], before the type it
    names (e.g. `Csv.CsvRow`, declared by stdlib/csv.march) exists at all, so
    the rewrite can only happen where the builtin is USED.  Without it a
    builtin returning `Csv.CsvRow` fails to unify with the bare `CsvRow` that
    matching on `CsvEof`/`Row` produces, in both directions.  Returns [ty]
    itself (physically) when nothing changes. *)
let rec canon_qualified_tcons env ty =
  match ty with
  | TRefine (base, b, p) ->
    let base' = canon_qualified_tcons env base in
    if base' == base then ty else TRefine (base', b, p)
  | _ ->
  match repr ty with
  | TCon (n, args) as t ->
    let args' = List.map (canon_qualified_tcons env) args in
    let n' = canon_type_name env n (List.length args) in
    if n' == n && List.for_all2 (==) args args' then t else TCon (n', args')
  | TArrow (a, b) as t ->
    let a' = canon_qualified_tcons env a and b' = canon_qualified_tcons env b in
    if a' == a && b' == b then t else TArrow (a', b')
  | TTuple ts as t ->
    let ts' = List.map (canon_qualified_tcons env) ts in
    if List.for_all2 (==) ts ts' then t else TTuple ts'
  | TRecord flds as t ->
    let flds' = List.map (fun (n, ft) -> (n, canon_qualified_tcons env ft)) flds in
    if List.for_all2 (fun (_, a) (_, b) -> a == b) flds flds' then t else TRecord flds'
  | TLin (l, t0) as t ->
    let t0' = canon_qualified_tcons env t0 in
    if t0' == t0 then t else TLin (l, t0')
  | t -> t

(** The last segment of a capability path: the name as WRITTEN in its
    declaration.  A `proof cap Live` inside `mod Session` has the path
    "Session.Live", so a hint spelled from the path suggests
    `proof cap Session.Live with ...`, which does not parse. *)
let cap_bare_name (cap_path : string) : string =
  match String.rindex_opt cap_path '.' with
  | None -> cap_path
  | Some i -> String.sub cap_path (i + 1) (String.length cap_path - i - 1)

(** [resolve_cap_dict_type env cap_path] — the record-type name, as registered
    in [env.records], of the runtime dictionary [cap_path] declares via
    `proof cap X with T`.  [None] when the capability declares no dictionary,
    or when the type it names is not a record in scope.

    Tries the declaring module's qualification first and falls back to the
    bare spelling only when that is absent.  The order matters: March has one
    global type namespace, so when two modules each declare `type Ops` the
    bare key "Ops" holds whichever was registered LAST, and a bare-first
    lookup hands one module's capability the other module's record ("expected
    `Ops` but got `Ops`", PR #601).  The bare fallback is still needed while
    the declaring module is being checked: a module's own records are
    registered under the bare name inside it and gain the qualified spelling
    only when the module is exported (typecheck.ml, [new_records]).

    When the bare key holds the SAME record as the qualified one (the usual,
    collision-free case) the bare spelling is returned, so the dictionary type
    prints and unifies exactly as the module's own references to it do; the
    parameterised-record arity note in [report_mismatch] keys on the two sides
    printing alike.  The qualified spelling is returned only when the bare key
    has been taken over by another module's record.  "Same" compares the
    field lists with each field's own linearity wrapper stripped: the prebind
    pass registers the qualified key before [check_decl] re-registers the bare
    one with [TyLinear]-wrapped fields.  Type names in [Ast.ty] carry their
    source spans, so two separate declarations never compare equal, even
    textually identical ones; if the comparison cannot be made the qualified
    spelling, always correct, is used. *)
let resolve_cap_dict_type env cap_path =
  match List.assoc_opt cap_path env.cap_dicts with
  | None -> None
  | Some d ->
    let bare = StrMap.find_opt d env.records in
    let qualified =
      match List.assoc_opt cap_path env.proof_caps with
      | Some m when m <> "" ->
        Option.map (fun r -> (m ^ "." ^ d, r)) (StrMap.find_opt (m ^ "." ^ d) env.records)
      | _ -> None
    in
    let same_decl (_, f1) (_, f2) =
      let unlin = List.map (fun (n, t) ->
          (n, match t with Ast.TyLinear (_, t) -> t | t -> t)) in
      try unlin f1 = unlin f2 with Invalid_argument _ -> false
    in
    match qualified, bare with
    | Some (_, r), Some b when same_decl b r -> Some d
    | Some (q, _), _ -> Some q
    | None, Some _ -> Some d
    | None, None -> None

(** True iff the bare type name [name] resolves to an `always_linear` type *here*
    — i.e. it is registered always_linear AND the current module does NOT declare
    its OWN same-named type (which shadows the imported/stdlib one).  Bridges the
    L4 gap (a user `type Handle` was silently infected by stdlib's `always_linear
    Handle` because promotion matched the bare name globally) using the current
    module's declaration as the shadow signal — the same current-module
    preference [lookup_ctor_in_type]/the ctor system already use.  This is a
    stopgap: the principled fix is module-qualified type identity
    (specs/plans/2026-07-17-fqn-type-ctor-identity.md), which subsumes it. *)
let resolves_always_linear name env =
  (* If the current module declares its OWN same-named type, that declaration
     shadows any imported one, so promotion follows *its* linearity: promote iff
     the current module's own qualified type is always_linear (both bare and
     qualified names are registered by DAlwaysLinearType).  Otherwise there is no
     local shadow and the bare/imported linearity applies. *)
  if env.current_module <> ""
     && StrMap.mem (env.current_module ^ "." ^ name) env.types
  then List.mem (env.current_module ^ "." ^ name) env.always_linear_types
  else List.mem name env.always_linear_types

(** `always_affine type T` is registered in the SAME list as its linear twin,
    under this key, so every path that fills or carries
    [env.always_linear_types] (the pre-pass, the declaration arm, nested and
    imported modules, a cached environment) covers it with no second
    registry to keep in step.  [resolves_always_linear] never sees these
    keys: a type name cannot contain `:`. *)
let always_affine_key name = "affine:" ^ name

(** [resolves_always_linear] for a type declared `always_affine type`: every
    binding of it is affine.  Same local-shadow rule. *)
let resolves_always_affine name env =
  if env.current_module <> ""
     && StrMap.mem (env.current_module ^ "." ^ name) env.types
  then List.mem (always_affine_key (env.current_module ^ "." ^ name)) env.always_linear_types
  else List.mem (always_affine_key name) env.always_linear_types

(** Resolve a bare constructor name to a candidate [ctor_info].  When several
    candidates share the bare name (e.g. two DIFFERENT modules each declaring
    their own `Shared`, kept distinct by [add_ctor] since Task 1 of the FQN
    dispatch-identity plan), prefer the candidate whose [ci_module] matches
    the reference's own LEXICAL current module — a bare `Shared` written
    inside `DcA`'s own code should mean `DcA`'s own `Shared`, not whichever
    candidate happens to be first in the internal list (order- and
    module-arrangement-dependent, and meaningless now that multiple genuinely
    different candidates can survive under one key). Falls back to the first
    candidate when the current module owns none of them (the caller is
    responsible for flagging that fallback as ambiguous when appropriate —
    see the `ECon`/`PatCon` cross-module hard-error check). *)
let lookup_ctor name env =
  match StrMap.find_opt name env.ctors with
  | None -> None
  | Some [] -> None
  | Some (first :: _ as cis) ->
    let is_canonical_monitor_key =
      match name with
      | "Down.Down"
      | "DownReason.Normal" | "DownReason.Killed" | "DownReason.Crash" -> true
      | _ -> false
    in
    if is_canonical_monitor_key then
      (* These exact type-qualified keys are the declaration-free runtime ABI.
         A nested user declaration contributes another candidate with the same
         short [ci_type], but its real public key is module-qualified
         ([Inner.Down], [DistLink.Crash], ...).  Never let registration order
         make the canonical spelling resolve to that user candidate. *)
      (match List.find_opt (fun ci -> ci.ci_module = "") cis with
       | Some _ as builtin -> builtin
       | None -> Some first)
    else
      (match List.find_opt (fun ci -> ci.ci_module = env.current_module) cis with
       | Some _ as preferred -> preferred
       | None -> Some first)

(** Same-module precedence for an UNQUALIFIED constructor reference.

    When two sibling modules in the same package define distinct types that
    share a constructor name (e.g. `IslandSocket.Registry(List(IslandHandler))`
    and `Islands.Registry(List(Descriptor))`), the bare-name entry in
    [env.ctors] holds BOTH candidates and [lookup_ctor] returns whichever was
    registered last — a single global winner shared by every module, regardless
    of which module's body is being checked.  Since March keys nominal types by
    bare name, both `Registry`s look identical at the type level; only the
    constructors' argument types differ, so the wrong candidate silently unifies
    the sibling's element type in (the observed "expected Descriptor but got
    IslandHandler").

    A module's own top-level definition must outrank a same-named one from a
    module it does not even import.  [prebind_mod_members] seeds a
    module-qualified key `Module.Ctor` (bare [ci_type]) for every module's
    public constructors, keyed by the ACCUMULATED, entry-unwrapped module path
    (e.g. a sibling `Islands` seeds `Islands.Registry`; a nested `mod Outer do
    mod Inner` under the unwrapped entry seeds `Inner.Registry`; a nested
    module under a non-entry `Outer` seeds `Outer.Inner.Registry`).  We look the
    bare name up under the current module's own such key first.

    The key must exactly match prebind's accumulated path.  [cap_qual_prefix]
    tracks precisely that path (accumulated across enclosing [DMod]s, empty at
    the TIR-unwrapped entry level — see its field doc).  At the unwrapped entry
    level [cap_qual_prefix] is "" while prebind still seeds under the entry
    module name, which [current_module] holds — so use [cap_qual_prefix] when
    set and fall back to [current_module] at the entry level.  This makes
    same-module precedence work for top-level siblings, dotted single-decl
    module names, AND arbitrarily nested modules.

    If the current module does not define [name] the key is absent and we fall
    through to the existing resolution — preserving imported names and
    d95fe942's order-independence for genuinely cross-module bare references,
    whose module path does not match the definer's.

    Ambiguity guard: the `Module.Ctor` key shares its STRING namespace with the
    `Type.Ctor` disambiguation form prebind also seeds (see the `bare_type_qctor`
    site).  When a module's leaf name coincides with a DIFFERENT package's TYPE
    name (real case: bastion `mod Gate` with an opaque `type Gate`, vs depot's
    `mod Depot.Gate` whose regular `type Gate` seeds the disambiguation key
    `Gate.Gate`), the `Gate.Gate` bucket holds BOTH ctors and the head is
    order-dependent — exactly the pollution same-module precedence is meant to
    avoid.  So only trust this key when it resolves UNAMBIGUOUSLY to one ctor;
    otherwise return None and let the caller fall through.  For an opaque type
    the module's own bare-`Ctor` key wins the head during its Pass-2 check (its
    private ctor is never prebind-seeded into the bare key, so nothing displaces
    it), making the bare fallback correct there. *)
let lookup_ctor_same_module name env =
  let self = if env.cap_qual_prefix <> "" then env.cap_qual_prefix
             else env.current_module in
  if self = "" || String.contains name '.' then None
  else match StrMap.find_opt (self ^ "." ^ name) env.ctors with
    | Some [ci] -> Some ci
    | _ -> None

(** Find the constructor [name] that belongs to [type_name] among the candidates
    registered under that bare name.  A bare constructor name can be shared by
    several ADTs (e.g. `Text` in both `Inline` and `XmlNode`); when more than
    one candidate matches [type_name] (the same-short-name cross-module
    collision case), prefer the one whose [ci_module] matches the reference's
    own lexical current module, same as [lookup_ctor] above. When the
    expected/scrutinee type is known, this lets us pick the candidate that
    actually matches it. *)
let lookup_ctor_in_type name type_name env =
  match StrMap.find_opt name env.ctors with
  | None -> None
  | Some cis ->
    let matching = List.filter (fun (ci : ctor_info) -> ci.ci_type = type_name) cis in
    (match List.find_opt (fun ci -> ci.ci_module = env.current_module) matching with
     | Some _ as preferred -> preferred
     | None -> (match matching with [] -> None | first :: _ -> Some first))

(** Like [lookup_ctor_in_type] but returns a candidate ONLY when it is the sole
    one whose parent type matches [type_name].  When two DISTINCT types in the
    same package share a constructor name (e.g. `IslandSocket.Registry` and
    `Islands.Registry`, both with bare [ci_type] "Registry"), an expected type
    of `Registry` matches BOTH candidates — [lookup_ctor_in_type] would return
    the order-dependent head, silently defeating same-module precedence.  This
    variant reports no match in that ambiguous case so the caller falls through
    to same-module resolution, while a KNOWN scrutinee type whose name is unique
    among the candidates (the Finding-1 case: local `Local = Reg(Int)` vs
    imported `Remote = Reg(String)`) still wins outright. *)
let lookup_ctor_in_type_unique name type_name env =
  match StrMap.find_opt name env.ctors with
  | Some cis ->
    (match List.filter (fun (ci : ctor_info) -> ci.ci_type = type_name) cis with
     | [ci] -> Some ci
     | _ -> None)
  | None -> None

(** Add [ci] under [key] in [ctors], keeping all infos for the same name.
    Deduplicates STRUCTURALLY (same ci_type, ci_module, ci_params, and
    ci_arg_tys) — but by MOVING the existing entry to the FRONT rather than
    no-op'ing.  Two types with the same short name but different arity (e.g.
    stdlib's `Tree(a)` and a user's `Tree`) are kept as distinct candidates.
    So are two DIFFERENT modules' identically-shaped ctors (e.g. both a
    nullary `Shared` on a type named `Thing`) — [ci_module] is part of the
    comparison (FQN dispatch-identity plan, Task 1) precisely so this case
    is no longer treated as "the same ctor" and does not collapse the
    second registration onto the first.

    Why move-to-front matters (sibling-ctor shadowing regression,
    2026-07-10): Pass-1 prebind seeds every nested module's bare ctor keys
    for order-independent cross-module resolution (d95fe942), in module
    declaration order — so a later sibling `mod B`'s `Mk` sits AHEAD of
    `mod A`'s same-named `Mk`.  Pass-2 then re-registers each module's own
    ctors (check_decl DType) right before checking that module's bodies —
    but the re-registration is structurally identical to the Pass-1 seed
    (SAME ci_module both times, since a module always re-registers its OWN
    ctors), so a no-op dedup left B's candidate at the head and A's OWN body
    resolved `Mk(1)` against B's `Mk(String)` ("expected String but got
    Int" pointing inside A).  Moving the re-registered entry to the front
    restores the declaring module's recency for its own body check (the
    pre-d95fe942 semantics) while keeping the Pass-1 seeds — and therefore
    the cross-module order-independence — intact.  A singleton list is
    unaffected; only genuinely shared names reorder.  Adding [ci_module] to
    the comparison does not disturb this: same-module re-registration always
    has matching [ci_module] on both sides, so it is unaffected; only
    cross-module identically-shaped ctors (previously wrongly deduped) now
    stay distinct. *)
let add_ctor (key : string) (ci : ctor_info) (ctors : ctor_info list StrMap.t) =
  let lst = Option.value ~default:[] (StrMap.find_opt key ctors) in
  let same c =
    c.ci_type = ci.ci_type
    && c.ci_module = ci.ci_module
    && c.ci_params = ci.ci_params
    && c.ci_arg_tys = ci.ci_arg_tys
  in
  if List.exists same lst then
    (match lst with
     | first :: _ when same first -> ctors   (* already at the front *)
     | _ -> StrMap.add key (ci :: List.filter (fun c -> not (same c)) lst) ctors)
  else StrMap.add key (ci :: lst) ctors

(* ── Parent-type index over [env.ctors] ────────────────────────────────
   Two questions are asked of the WHOLE constructor table per match and per
   type mention: "which bare-keyed constructors belong to type T"
   ([Typecheck_exhaustive.ctors_for_type]) and "is N a variant type"
   ([Typecheck_unify.name_is_variant], asked by [contains_linear] and record
   expansion).  Each used to be a full scan.  The table grows with every
   `@[endpoints]` protocol (a `<P>_Msg` type, role modules, their qualified
   aliases), and so does the number of matches that ask, so `--check` of one
   module with six protocols took ~8 minutes
   (specs/progress/2026-09-28-endpoints-frontend-superlinear-in-protocol-count.md).

   [env.ctors] is an immutable map, so its physical identity names its
   contents: an index built for one map value is valid for exactly that value.
   While declarations are still being registered the map changes between
   queries, and building an index per change would cost more than the scan it
   replaces, so a map is scanned directly until it has been asked about
   [ctor_index_build_after] times, and indexed from then on. *)
type ctor_type_index = {
  cti_src : ctor_info list StrMap.t;
  cti_bare_by_type : (string, (string * ctor_info) list) Hashtbl.t;
      (** ci_type -> [(bare key, first ci of that type under it)], in
          DESCENDING key order: the order [StrMap.fold] with a cons builds. *)
  cti_variant_names : (string, unit) Hashtbl.t;
      (** Every [ci_type] under any key, plus every suffix of it after a '.'. *)
}

let ctor_index_build_after = 3
let ctor_index_cache : ctor_type_index list ref = ref []
let ctor_index_cache_cap = 8
let ctor_index_pending : (ctor_info list StrMap.t * int) ref =
  ref (StrMap.empty, 0)

let build_ctor_type_index (ctors : ctor_info list StrMap.t) : ctor_type_index =
  let by_type = Hashtbl.create 1024 and names = Hashtbl.create 1024 in
  StrMap.iter (fun k cis ->
      List.iter (fun (ci : ctor_info) ->
          let t = ci.ci_type in
          Hashtbl.replace names t ();
          String.iteri (fun i c ->
              if c = '.' then
                Hashtbl.replace names
                  (String.sub t (i + 1) (String.length t - i - 1)) ()) t)
        cis;
      if not (String.contains k '.') then begin
        (* One entry per distinct parent type under this key, carrying the
           FIRST info of that type — what [List.find_opt] on [cis] returns. *)
        let seen = ref [] in
        List.iter (fun (ci : ctor_info) ->
            if not (List.mem ci.ci_type !seen) then begin
              seen := ci.ci_type :: !seen;
              let prev =
                Option.value ~default:[] (Hashtbl.find_opt by_type ci.ci_type) in
              Hashtbl.replace by_type ci.ci_type ((k, ci) :: prev)
            end) cis
      end) ctors;
  { cti_src = ctors; cti_bare_by_type = by_type; cti_variant_names = names }

(** The index for [ctors], or [None] while [ctors] is still too new to be
    worth indexing (the caller scans instead). *)
let ctor_type_index (ctors : ctor_info list StrMap.t) : ctor_type_index option =
  match List.find_opt (fun i -> i.cti_src == ctors) !ctor_index_cache with
  | Some _ as hit -> hit
  | None ->
    let src, n = !ctor_index_pending in
    let n = if src == ctors then n + 1 else 1 in
    if n < ctor_index_build_after then begin
      ctor_index_pending := (ctors, n); None
    end else begin
      ctor_index_pending := (StrMap.empty, 0);
      let idx = build_ctor_type_index ctors in
      ctor_index_cache :=
        idx :: List.filteri (fun i _ -> i < ctor_index_cache_cap - 1) !ctor_index_cache;
      Some idx
    end

(** Bare-keyed constructors whose parent type is exactly [type_name], each
    with the first info of that type under its key, in descending key order. *)
let bare_ctors_of_type (ctors : ctor_info list StrMap.t) (type_name : string)
    : (string * ctor_info) list =
  match ctor_type_index ctors with
  | Some idx ->
    Option.value ~default:[] (Hashtbl.find_opt idx.cti_bare_by_type type_name)
  | None ->
    StrMap.fold (fun k cis acc ->
        if String.contains k '.' then acc
        else
          match List.find_opt (fun (ci : ctor_info) -> ci.ci_type = type_name) cis with
          | Some ci -> (k, ci) :: acc
          | None -> acc
      ) ctors []

(** The value of [own_records] while checking the module whose body is
    [decls], nested in a module whose value is [outer]: the record types
    [decls] declares at its own level, and each of [outer] that [decls] does
    not redeclare (as a record, variant or alias). *)
let own_records_in ~(outer : string list) (decls : Ast.decl list) : string list =
  let records, others = List.fold_left (fun (records, others) -> function
      | Ast.DType (_, n, _, Ast.TDRecord _, _)
      | Ast.DAlwaysLinearType (_, _, n, _, Ast.TDRecord _, _) ->
        (n.txt :: records, others)
      | Ast.DType (_, n, _, _, _) | Ast.DAlwaysLinearType (_, _, n, _, _, _) ->
        (records, n.txt :: others)
      | _ -> (records, others)) ([], []) decls
  in
  records
  @ List.filter (fun n -> not (List.mem n others || List.mem n records)) outer

(** True when some constructor's parent type is [name], or ends in
    ["." ^ name]. *)
let ctors_name_a_variant (ctors : ctor_info list StrMap.t) (name : string) : bool =
  match ctor_type_index ctors with
  | Some idx -> Hashtbl.mem idx.cti_variant_names name
  | None ->
    let matches ci_type =
      ci_type = name ||
      (let n = String.length name and l = String.length ci_type in
       l > n && ci_type.[l - n - 1] = '.' && String.sub ci_type (l - n) n = name)
    in
    StrMap.exists
      (fun _ cis -> List.exists (fun (ci : ctor_info) -> matches ci.ci_type) cis)
      ctors

(* ── Qualified module resolution ─────────────────────────────────────
   When a qualified name like "Map.get" isn't in the local env, we load
   the module via the registry and inject its exports into env on demand. *)

(** Simple edit distance for "did you mean" suggestions. *)
let edit_distance (a : string) (b : string) : int =
  let m = String.length a and n = String.length b in
  if m = 0 then n
  else if n = 0 then m
  else begin
    let d = Array.make_matrix (m + 1) (n + 1) 0 in
    for i = 0 to m do d.(i).(0) <- i done;
    for j = 0 to n do d.(0).(j) <- j done;
    for i = 1 to m do
      for j = 1 to n do
        let cost = if a.[i-1] = b.[j-1] then 0 else 1 in
        d.(i).(j) <- min (min (d.(i-1).(j) + 1) (d.(i).(j-1) + 1))
                         (d.(i-1).(j-1) + cost)
      done
    done;
    d.(m).(n)
  end

(** Split a qualified name "Mod.member" into (module, member).
    Returns None if the name contains no dot.

    Splits at the LAST dot, not the first: [member] is always a single
    trailing identifier (a function/type/ctor name, never itself dotted), so
    everything before it is the module path — correct for both flat stdlib
    names ("List.map") and dotted ones ("Js.Canvas.draw_node", where the
    module is "Js.Canvas" and rindex is needed to avoid mis-splitting into
    module "Js" + member "Canvas.draw_node", which no stdlib file can ever
    satisfy). App-local multi-component paths like "Conduit.Storage.foo"
    (interface methods registered under a shorter suffix) are unaffected:
    [Module_registry.ensure_loaded] on "Conduit.Storage" misses exactly as
    it did on "Conduit" before, since neither is a real stdlib module, so
    every caller's existing miss-and-fall-through behavior is unchanged —
    this only adds resolution for module paths that genuinely exist. *)
let split_qualified (name : string) : (string * string) option =
  match String.rindex_opt name '.' with
  | None -> None
  | Some i ->
    Some (String.sub name 0 i, String.sub name (i + 1) (String.length name - i - 1))

(** [env] without the module [m]: its qualified names, and the bare
    constructors it exports.  For a session (the REPL, the editor) whose env
    already holds the stdlib's `Config` when a user's `mod Config` takes its
    place; a build drops the stdlib module before checking anything. *)
let forget_module (m : string) (env : env) : env =
  let prefix = m ^ "." in
  let other k _ = not (String.starts_with ~prefix k) in
  let ctors = StrMap.filter_map (fun k cis ->
      if not (other k ()) then None
      else match List.filter (fun (ci : ctor_info) -> ci.ci_module <> m) cis with
        | [] -> None
        | cis -> Some cis) env.ctors in
  { env with
    vars = StrMap.filter other env.vars;
    types = StrMap.filter other env.types;
    ctors;
    records = StrMap.filter other env.records;
    ty_aliases = StrMap.filter other env.ty_aliases;
    qual_fn_arities = StrMap.filter other env.qual_fn_arities;
    qual_fn_names = StrMap.filter other env.qual_fn_names }

(** Suggest a module name similar to [name] from stdlib files on disk. *)
let suggest_module_name (name : string) : string option =
  match March_modules.Module_registry.find_stdlib_dir () with
  | None -> None
  | Some dir ->
    let best = ref None in
    let best_dist = ref max_int in
    (try
       let entries = Sys.readdir dir in
       (* Sort so equal-distance ties break deterministically. *)
       Array.sort compare entries;
       Array.iter (fun entry ->
         if Filename.check_suffix entry ".march" then begin
           let base = Filename.chop_suffix entry ".march" in
           (* Suggest the name the file DECLARES (`BigInt` for bigint.march),
              falling back to the CamelCase of its filename. *)
           let mod_name =
             match March_modules.Module_registry.declared_module_of_file
                     (Filename.concat dir entry) with
             | Some m -> m
             | None ->
               let parts = String.split_on_char '_' base in
               String.concat "" (List.map String.capitalize_ascii parts)
           in
           let d = edit_distance (String.lowercase_ascii name) (String.lowercase_ascii mod_name) in
           (* d = 0 is a case-only difference (`Bigint` vs `BigInt`): the
              best suggestion there is, not a reason to skip. *)
           if mod_name <> name && d < !best_dist && d <= 2 then begin
             best := Some mod_name;
             best_dist := d
           end
         end
       ) entries
     with _ -> ());
    !best

(** The declared scheme of a function read from the registry, built from its
    annotations; [None] when they do not give one.  Set by [Typecheck]
    ([prebind_fn_scheme], which is defined after this module). *)
let registry_fn_scheme : (Ast.fn_def -> scheme option) ref = ref (fun _ -> None)

(** Load a module's exports into an env, returning the updated env.
    Injects "Mod.name" bindings for functions/values, types, and constructors.
    Cross-module interface exports are NOT injected here: registry-loaded
    modules are stdlib (which declares no interfaces) and REPL fragments, whose
    interface methods [prebind_interface_decl] already binds under both
    [Iface.m] and [Mod.Iface.m]. A forward hook meant to do it here never had a
    reader and was removed 2026-09-11
    (specs/2026-09-11-correctness-fixes-design.md §4). *)
let load_module_into_env (mod_name : string) (exports : March_modules.Module_registry.module_exports) (env : env) : env =
  List.fold_left (fun env entry ->
    let open March_modules.Module_registry in
    let qname = mod_name ^ "." ^ entry.ex_name in
    match entry.ex_kind with
    | ExFn | ExValue ->
      (* Visibility gate (mirrors the [ExCtor] arm below): a private [pfn] /
         private [let] is NOT importable across modules. Skipping the binding
         here (rather than adding it) lets the later [lookup_var] miss fall
         through to [qualified_error_msg], which detects [not e.ex_public] and
         reports "<name> is private to module `<mod>`." — the same message the
         [ExCtor] path already produces for private constructors.
         [ExType]/[ExRecord] stay UNGATED on purpose: March uses the opaque-type
         pattern, where a private [ptype]'s bare NAME stays referenceable across
         modules (e.g. `ConsistentHash.HashRing(String)` on a param) while
         only its CONSTRUCTOR is hidden — enforced by the [ExCtor] gate below.
         [ExFn] additionally seeds [qual_fn_names] so the [EVar] reference-
         recording hook can tell a genuine function export (`ExFn`) apart
         from a plain value/constant export (`ExValue`) — see
         [qual_fn_names]'s doc comment. *)
      if not entry.ex_public then env
      else if StrMap.mem qname env.vars then env
      else
        (* A function export is bound at its annotated signature where the
           annotations give one.  It used to be a fresh variable always, so
           any call typechecked: `LazyNicheProbe.first_or(true, "x")` was
           accepted and crashed the native REPL, and a result of unknown type
           printed as its tagged word.  An unannotated or exotic signature
           keeps the placeholder, as [prebind_fn_scheme] documents. *)
        (* Only for a lazily loaded stdlib module (Stdlib_manifest's
           allowlist), the case that crashed.  Every other route into the
           registry still gets the placeholder: a stdlib-less check (the
           compiler's own test harness) reaches the whole stdlib this way,
           where `println` is the bare builtin returning `()`, and typing
           `Authority.ignore` there rejected nine programs that compile.
           Widening it to dependencies and those checks is
           todos/2026-11-26-registry-fn-exports-untyped-outside-lazy-stdlib.md. *)
        let typed_exports =
          let file = March_modules.Module_registry.module_name_to_filename mod_name in
          List.mem file March_modules.Stdlib_manifest.lazily_loaded_allowlist
          || List.mem file March_modules.Stdlib_manifest.typed_registry_exports in
        let scheme =
          match entry.ex_fn with
          | Some def when typed_exports ->
            (match !registry_fn_scheme def with
             | Some sch -> sch
             | None -> Mono (fresh_var 0))
          | _ -> Mono (fresh_var 0) in
        let env = { env with vars = StrMap.add qname scheme env.vars } in
        (match entry.ex_kind with
         | ExFn -> { env with qual_fn_names = StrMap.add qname () env.qual_fn_names }
         | _ -> env)
    | ExType arity ->
      (* Register the qualified name AND the BARE type name.  March uses a single
         global type namespace (see [surface_ty]'s [canon_name]): a type's bare
         name is its canonical identity, and a sibling module resolves a peer
         type UNQUALIFIED (`scope : UniqueScope`, no `use`/`import`).  When the
         defining module is PREBOUND FROM SOURCE, [prebind_mod_members] (:8931)
         seeds the bare name; when it is loaded from the compiled Module_registry
         instead (e.g. a dependency in the `--compile`/`--test` unit), only the
         qualified key was seeded — so expanding a registry-loaded RECORD whose
         field references a bare sibling type failed with a bogus "I cannot find
         `UniqueScope`" pointing at the definer's field span.  Seed the bare name
         too, first-wins (don't clobber a name a source module already bound),
         mirroring the source-prebind path. *)
      let env = if StrMap.mem qname env.types then env
                else { env with types = StrMap.add qname arity env.types } in
      if StrMap.mem entry.ex_name env.types then env
      else { env with types = StrMap.add entry.ex_name arity env.types }
    | ExRecord (arity, field_decls) ->
      let param_names = List.init arity (fun i -> Printf.sprintf "$t%d" i) in
      let env1 = if StrMap.mem qname env.types then env
                 else { env with types = StrMap.add qname arity env.types } in
      (* Bare type name too — see the [ExType] arm's rationale. *)
      let env1 = if StrMap.mem entry.ex_name env1.types then env1
                 else { env1 with types = StrMap.add entry.ex_name arity env1.types } in
      (* Register the record's fields under BOTH the qualified and bare keys so a
         bare cross-module reference (or a peer module's bare field type) expands
         structurally instead of staying an opaque TCon. *)
      let env1 = { env1 with records = StrMap.add qname (param_names, field_decls) env1.records } in
      if StrMap.mem entry.ex_name env1.records then env1
      else { env1 with records = StrMap.add entry.ex_name (param_names, field_decls) env1.records }
    | ExCtor _ when not entry.ex_public -> env
    | ExCtor (parent_type, _ctor_arity) ->
      begin
        (* Find the parent type's param names from the module's type exports *)
        let type_arity = List.fold_left (fun acc e ->
          match e.ex_kind with ExType a when e.ex_name = parent_type -> a | _ -> acc
        ) 0 exports.me_entries in
        let param_names = List.init type_arity (fun i ->
          Printf.sprintf "$t%d" i) in
        let arg_tys = List.init _ctor_arity (fun i ->
          Ast.TyVar { txt = Printf.sprintf "$a%d" i; span = Ast.dummy_span }) in
        let ci = {
          (* BARE, not [mod_name ^ "." ^ parent_type]: March has one global
             type namespace and a module-declared type's canonical identity
             is its bare name — every in-file constructor site uses
             [ci_type = name.txt], and a qualified annotation `File.FileError`
             canonicalizes to bare `FileError` in [surface_ty]. This arm was
             the one place minting a QUALIFIED type, so `Err(File.NotFound(p))`
             produced `File.FileError` and could never unify with the bare
             `FileError` every annotation and builtin denotes ("expected
             `FileError` but got `File.FileError`"). Found via
             specs/2026-09-11-correctness-fixes-design.md §2. *)
          ci_type = parent_type;
          ci_params = param_names;
          ci_arg_tys = arg_tys;
          ci_module = mod_name;
          ci_vis = if entry.ex_public then Ast.Public else Ast.Private;
          (* Only a name + arity crosses the export bridge, not the original
             ctor_info record — this is the one place ci_is_actor_msg can't be
             read off a known fact, so it's derived the same way
             Tir_names.is_actor_msg_name does post-lowering (see that
             function's doc comment for why the "_Msg"-suffix collision risk
             is accepted there); see this field's own doc comment above. *)
          ci_is_actor_msg =
            (let sfx = "_Msg" in
             let nl = String.length parent_type and sl = String.length sfx in
             nl > sl && String.sub parent_type (nl - sl) sl = sfx);
          (* Never a call constructor: [Module_registry.extract_exports]
             exports a [DType]'s variants only, and an actor's message
             constructors come from its [DActor], which it does not export.
             Every build that calls an actor of another module (one program,
             MARCH_LIB_PATH, a REPL `:load`) checks that actor's declaration
             itself (progress/2026-12-18-typed-call-ctor-export-bridge.md). *)
          ci_reply = None;
        } in
        { env with ctors = add_ctor qname ci env.ctors }
      end
    | ExInterface _ -> env  (* not injected; see the doc comment above *)
  ) env exports.me_entries

(** Try to resolve a qualified variable by loading its module.
    Returns (updated_env, scheme option). *)
let resolve_qualified_var (name : string) (env : env) : env * scheme option =
  match split_qualified name with
  | None -> env, None
  | Some (mod_name, _member) ->
    match March_modules.Module_registry.ensure_loaded mod_name with
    | None -> env, None
    | Some exports ->
      let env' = load_module_into_env mod_name exports env in
      env', lookup_var name env'

(** Try to resolve a qualified type by loading its module.
    Returns (updated_env, arity option). *)
let resolve_qualified_type (name : string) (env : env) : env * int option =
  match split_qualified name with
  | None -> env, None
  | Some (mod_name, _member) ->
    match March_modules.Module_registry.ensure_loaded mod_name with
    | None -> env, None
    | Some exports ->
      let env' = load_module_into_env mod_name exports env in
      env', lookup_type name env'

(** [canon_qualified_tcons] for a builtin's signature at a use site, first
    loading the module of every qualified type name whose bare name is not in
    scope yet, exactly as [surface_ty] does for a written `Mod.T`.  Without
    the load, a builtin typed with `Authority.Layer` stays qualified in a
    module that has not named `Authority`'s types yet, and fails to unify
    with the bare `Layer` its constructor produces.  The loaded env is used
    for the lookup only. *)
let canon_builtin_sig env ty =
  let rec quals acc = function
    | TCon (n, args) ->
      List.fold_left quals (if String.contains n '.' then n :: acc else acc) args
    | TArrow (a, b) -> quals (quals acc a) b
    | TTuple ts -> List.fold_left quals acc ts
    | _ -> acc
  in
  let env' =
    List.fold_left (fun env n ->
        match String.rindex_opt n '.' with
        | Some i when lookup_type (String.sub n (i + 1) (String.length n - i - 1)) env = None ->
          fst (resolve_qualified_type n env)
        | _ -> env)
      env (quals [] (repr ty)) in
  canon_qualified_tcons env' ty

(** Try to resolve a qualified constructor by loading its module.
    Returns (updated_env, ctor_info option). *)
let resolve_qualified_ctor (name : string) (env : env) : env * ctor_info option =
  match split_qualified name with
  | None -> env, None
  | Some (mod_name, _member) ->
    match March_modules.Module_registry.ensure_loaded mod_name with
    | None -> env, None
    | Some exports ->
      let env' = load_module_into_env mod_name exports env in
      env', lookup_ctor name env'

(** True if [name] is a dotted qualified reference (`Mod.member`) whose
    `member` is CONFIRMED private — either an in-file nested module's `pfn` /
    private `let` (via [env.local_mods]) or a private export of a module
    reachable through the registry.  Used to stop [EVar]'s progressive
    dot-suffix fallback (see its use site) from silently resolving a privacy
    violation to an unrelated same-named global (e.g. a bare interface
    method or builtin) instead of reporting the violation. *)
let is_confirmed_private_qualified (name : string) (env : env) : bool =
  match split_qualified name with
  | None -> false
  | Some (mod_name, member) ->
    (match StrMap.find_opt mod_name env.local_mods with
     | Some priv when List.mem member priv -> true
     | _ ->
       match March_modules.Module_registry.ensure_loaded mod_name with
       | None -> false
       | Some exports ->
         let open March_modules.Module_registry in
         List.exists (fun e -> e.ex_name = member && not e.ex_public) exports.me_entries)

(** The private constructors the program's own modules declare: constructor
    -> (module path, type).  Filled by [note_private_ctors] at the start of a
    check; the stdlib's come from the module registry. *)
let program_private_ctors : (string, string * string) Hashtbl.t = Hashtbl.create 16

let rec note_private_ctors ?(path = "") (decls : Ast.decl list) : unit =
  List.iter (function
      | Ast.DType (vis, t, _, Ast.TDVariant vs, _)
      | Ast.DAlwaysLinearType (_, vis, t, _, Ast.TDVariant vs, _) when path <> "" ->
        List.iter (fun (v : Ast.variant) ->
            if vis = Ast.Private || v.Ast.var_vis = Ast.Private then
              Hashtbl.add program_private_ctors v.Ast.var_name.txt (path, t.Ast.txt)) vs
      | Ast.DMod (n, _, ds, _) ->
        note_private_ctors ~path:(if path = "" then n.Ast.txt else path ^ "." ^ n.Ast.txt) ds
      | _ -> ()) decls

(** What the program's own modules declare that a reference can name as a
    value: module path -> (member, what it is).  The entry module is here
    under its name, its nested modules both under their own names and below
    it.  Filled by [note_program_members] at the start of a check. *)
type member_kind =
  | Fn_member | Let_member | Private_member
  | Method_member of string   (** a method of this interface *)

(* The member name that marks a path as a top-level module of the program. *)
let top_level_mark = "<top>"

let program_members : (string, string * member_kind) Hashtbl.t = Hashtbl.create 64

let note_program_members ~(entry : string) ~(entry_file : string) (decls : Ast.decl list) : unit =
  Hashtbl.reset program_members;
  let rec go paths decls =
    let add name kind =
      List.iter (fun p -> Hashtbl.add program_members p (name, kind)) paths in
    List.iter (function
        | Ast.DFn (def, _) ->
          add def.Ast.fn_name.txt
            (if def.fn_vis = Ast.Public then Fn_member else Private_member)
        | Ast.DLet (vis, { bind_pat = Ast.PatVar n; _ }, _) ->
          add n.Ast.txt (if vis = Ast.Public then Let_member else Private_member)
        | Ast.DExtern (edef, _) ->
          List.iter (fun (ef : Ast.extern_fn) -> add ef.ef_name.txt Fn_member) edef.ext_fns
        | Ast.DInterface (idef, _) ->
          List.iter (fun (md : Ast.method_decl) ->
              if not (List.mem_assoc md.md_name.txt (Hashtbl.find_all program_members (List.hd paths)))
              then add md.md_name.txt (Method_member idef.iface_name.txt)) idef.iface_methods
        | Ast.DMod (n, _, inner, _) ->
          (* The empty name marks the path as a module, whatever it holds. *)
          let inner_paths = List.map (fun p -> p ^ "." ^ n.Ast.txt) paths in
          List.iter (fun p -> Hashtbl.add program_members p ("", Private_member)) inner_paths;
          go inner_paths inner
        | _ -> ()) decls in
  let of_entry d =
    entry_file <> "" && not (Typecheck_layer.from_other_file ~entry_file d) in
  let entry_decls = List.filter of_entry decls in
  if entry_decls <> [] then begin
    Hashtbl.add program_members entry ("", Private_member);
    go [ entry ] entry_decls
  end;
  List.iter (fun d -> match d with
      | Ast.DMod (n, _, inner, _) ->
        Hashtbl.add program_members n.Ast.txt
          ((if of_entry d then "" else top_level_mark), Private_member);
        go [ n.Ast.txt ] inner
      | _ -> ()) decls

let forget_program_members () = Hashtbl.reset program_members

let is_program_module (path : string) : bool = Hashtbl.mem program_members path

let program_member (path : string) (member : string) : member_kind option =
  List.assoc_opt member (Hashtbl.find_all program_members path)

(** Whether the code [env] is for is written inside the program module [q].
    Not by the names alone: `MyApp.Router`, in its own file, is another
    top-level module than `MyApp`. *)
let written_inside (q : string) (env : env) : bool =
  let within ~top p = p = top || String.starts_with ~prefix:(top ^ ".") p in
  let rec top_of p =
    if program_member p top_level_mark <> None then Some p
    else Option.bind (split_qualified p) (fun (outer, _) -> top_of outer) in
  match if env.cap_qual_prefix = "" then None else top_of env.cap_qual_prefix with
  | Some top -> within ~top q && within ~top:q env.cap_qual_prefix
  | None -> top_of q = None

(** The program module that [name] (`M.f`) is qualified with and that cannot
    answer for it: it has no such public function or `let`, and the reference
    is not written inside it.  The dot-suffix fallback must not then resolve
    the bare `f`, which is some other `f` (a builtin's, the prelude's).

    A method of an interface [M] declares is refused too: a method belongs to
    its interface, not to the module
    (specs/progress/2026-08-03-interface-method-names-qualifiability-disposition.md),
    and the interpreter cannot run the call.  A method of some other interface
    is left to the fallback. *)
let program_module_lacks (name : string) (env : env) : bool =
  match split_qualified name with
  | None -> false
  | Some (q, member) ->
    Hashtbl.mem program_members q
    && not (written_inside q env)
    && (match program_member q member with
        | Some (Fn_member | Let_member) -> false
        | Some (Private_member | Method_member _) -> true
        | None ->
          not (StrMap.exists (fun _ (i : Ast.interface_def) ->
              List.exists (fun (m : Ast.method_decl) -> m.md_name.txt = member) i.iface_methods)
              env.interfaces))

(** The module-level `let` that [name] names, or goes through
    (`App.table.go`), in one of the program's own modules. *)
let rec program_let_of (name : string) : (string * string) option =
  match split_qualified name with
  | None -> None
  | Some (q, member) ->
    if program_member q member = Some Let_member then Some (q, member)
    else program_let_of q

(** The module-level `let` that the unresolved bare [name] would be if an
    import in its file could bring it in (`import App`, then `limit`). *)
let imported_let (name : Ast.name) (env : env) : string option =
  Hashtbl.fold (fun path (member, kind) acc ->
      let q = path ^ "." ^ name.txt in
      if acc = None && kind = Let_member && member = name.txt
         && List.exists (fun ie ->
             ie.ie_span.Ast.file = name.span.Ast.file && ie.ie_matches q)
           !(env.import_tracker)
      then Some q else acc) program_members None

(** The module and type of the private constructor that [name] (`C`, `M.C` or
    `M.T.C`), which resolved to nothing, spells. *)
let private_ctor_of (name : string) : (string * string) option =
  let open March_modules.Module_registry in
  let qual, ctor = match split_qualified name with
    | Some (q, c) -> Some q, c
    | None -> None, name in
  (* `M` or `M.T`, `M` written from any enclosing module. *)
  let spells q (m, t) =
    let ends s = q = s || String.ends_with ~suffix:("." ^ q) s in
    ends m || ends (m ^ "." ^ t) in
  let own = Hashtbl.find_all program_private_ctors ctor in
  let from_registry m t =
    match ensure_loaded m with
    | None -> None
    | Some exports ->
      List.find_map (fun e -> match e.ex_kind with
          | ExCtor (ty, _) when e.ex_name = ctor && not e.ex_public
                             && Option.fold ~none:true ~some:((=) ty) t -> Some (m, ty)
          | _ -> None) exports.me_entries in
  match qual with
  | Some q ->
    (match List.find_opt (spells q) own with
     | Some _ as r -> r
     | None ->
       match from_registry q None with
       | Some _ as r -> r
       | None ->
         match split_qualified q with
         | Some (m, t) -> from_registry m (Some t)
         | None -> None)
  | None ->
    (match own with
     | [ one ] -> Some one
     | _ :: _ -> None
     (* `Decimal(3, 2)`: the module is most often named like the type. *)
     | [] -> if find_stdlib_file ctor <> None then from_registry ctor (Some ctor) else None)

(** The public functions of [m] that make a value of its type [t] ([`Build]) or
    take one apart ([`Match]), best first, at most three: what to use instead
    of a private constructor. *)
let public_fns_for ~(use : [ `Build | `Match ]) (m : string) (t : string) (env : env) : string list =
  let prefix = m ^ "." in
  let is_t ty = match repr ty with
    | TCon (n, _) -> n = t || n = prefix ^ t || String.ends_with ~suffix:("." ^ prefix ^ t) n
    | _ -> false in
  let rec split acc ty = match repr ty with
    | TArrow (a, r) -> split (a :: acc) r
    | r -> (List.rev acc, r) in
  let rec makes r = is_t r || (match repr r with
      | TCon (("Option" | "Result"), a :: _) -> makes a
      | _ -> false) in
  let good = match use with
    | `Build -> [ "new"; "empty"; "make"; "from_"; "of_"; "parse"; "build"; "unfold"; "open" ]
    | `Match -> [ "value"; "to_"; "get"; "size"; "len" ] in
  let rank f =
    let rec go i = function
      | [] -> i
      | p :: _ when String.starts_with ~prefix:p f -> i
      | _ :: rest -> go (i + 1) rest in
    go 0 good in
  StrMap.fold (fun k sch acc ->
      match String.starts_with ~prefix k with
      | false -> acc
      | true ->
        let f = String.sub k (String.length prefix) (String.length k - String.length prefix) in
        let ty = match sch with Mono ty | Poly (_, _, ty) -> ty in
        let params, r = split [] ty in
        let ok = not (String.contains f '.') && match use with
          | `Build -> makes r && not (List.exists is_t params)
          | `Match ->
            (* Lemmas and other Unit-returning functions give the caller
               no value to read in place of a constructor pattern. *)
            (match params, repr r with
             | _, (TTuple [] | TCon ("Unit", [])) -> false
             | p :: rest, _ -> is_t p && not (makes r) && not (List.exists is_t rest)
             | [], _ -> false) in
        if ok then (rank f, k) :: acc else acc) env.vars []
  |> List.sort compare |> List.filteri (fun i _ -> i < 3) |> List.map snd

(** The [private_constructor] error for the constructor [name], when that is
    why it did not resolve. *)
let private_ctor_msg ~(use : [ `Build | `Match ]) (name : string) (env : env) : string option =
  match private_ctor_of name with
  | None -> None
  | Some (m, t) ->
    let ctor = match split_qualified name with Some (_, c) -> c | None -> name in
    let fns = List.map (Printf.sprintf "`%s`") (public_fns_for ~use m t env) in
    let instead = match fns with
      | [] -> Printf.sprintf "Use the public functions of `%s` instead." m
      | _ ->
        let all = match List.rev fns with
          | [ one ] -> one
          | last :: rest -> String.concat ", " (List.rev rest) ^ " or " ^ last
          | [] -> "" in
        (match use with
         | `Build -> Printf.sprintf "Build one with %s." all
         | `Match -> Printf.sprintf "Read one with %s." all) in
    Some (Printf.sprintf
            "`%s` is a private constructor of `%s.%s`: only module `%s` can %s it.\n%s"
            ctor m t m (match use with `Build -> "build a value with" | `Match -> "match on") instead)

(** Produce an error message for a qualified name that failed to resolve. *)
let qualified_error_msg (name : string) (env : env) : string =
  match split_qualified name with
  | None -> Printf.sprintf "I cannot find `%s`." name
  | Some (mod_name, member)
    when (match StrMap.find_opt mod_name env.local_mods with
          | Some priv -> List.mem member priv
          | None -> false) ->
    (* An in-file nested module `mod_name` declares `member` privately (`pfn` /
       private `let`).  Private members are never exported into [env.vars], so
       the registry lookup below would misreport "Unknown module" for a module
       that plainly exists in this file.  Report the real cause instead. *)
    Printf.sprintf "Function `%s` is private to module `%s`." member mod_name
  | Some (mod_name, member) when program_member mod_name member = Some Private_member ->
    Printf.sprintf "Function `%s` is private to module `%s`." member mod_name
  | Some (mod_name, member)
    when (match program_member mod_name member with Some (Method_member _) -> true | _ -> false) ->
    let iface = match program_member mod_name member with
      | Some (Method_member i) -> i | _ -> "" in
    Printf.sprintf
      "`%s` is a method of interface `%s`, not a function of module `%s`. Call it `%s(...)`: \
       the implementation is chosen by the argument's type."
      member iface mod_name member
  | Some _ when program_let_of name <> None ->
    (* A module's `let` has a type only once the module is checked.  This
       reference is checked before that: the entry module is always checked
       last, and two modules that use each other have no other order. *)
    let q, l = Option.get (program_let_of name) in
    Printf.sprintf
      "`%s` is a module-level `let` of `%s`, which is checked after this module, so its \
       value cannot be used here.\n\
       A function can: write `fn %s() do ... end` in `%s` and call `%s.%s()`, or move the \
       `let` to a module that `%s` and this one both use."
      l q l q q l q
  | Some (mod_name, member)
    when Hashtbl.mem program_members mod_name && program_member mod_name member = None ->
    let near =
      Hashtbl.find_all program_members mod_name
      |> List.filter_map (fun (n, k) ->
          if k = Fn_member
          && edit_distance (String.lowercase_ascii member) (String.lowercase_ascii n) <= 2
          then Some n else None)
      |> List.sort_uniq compare in
    Printf.sprintf "Module `%s` does not export `%s`.%s" mod_name member
      (match near with
       | [] -> ""
       | ss -> " Did you mean "
               ^ String.concat " or " (List.map (fun s -> Printf.sprintf "`%s.%s`" mod_name s) ss)
               ^ "?")
  | Some (mod_name, member) ->
    match March_modules.Module_registry.ensure_loaded mod_name with
    | None ->
      let hint = match suggest_module_name mod_name with
        | Some s -> Printf.sprintf " Did you mean `%s`?" s
        | None -> ""
      in
      Printf.sprintf "Unknown module `%s`.%s" mod_name hint
    | Some exports ->
      (* Module exists but member not found — check private *)
      let open March_modules.Module_registry in
      let priv = List.find_opt (fun e -> e.ex_name = member && not e.ex_public) exports.me_entries in
      match priv with
      | Some _ ->
        Printf.sprintf "Function `%s` is private to module `%s`." member mod_name
      | None ->
        let public_names = List.filter_map (fun e ->
          if e.ex_public then Some e.ex_name else None
        ) exports.me_entries in
        let suggestions = List.filter (fun n ->
          edit_distance (String.lowercase_ascii member) (String.lowercase_ascii n) <= 2
        ) public_names in
        let hint = match suggestions with
          | [] -> ""
          | ss -> " Did you mean " ^ String.concat " or " (List.map (fun s -> Printf.sprintf "`%s.%s`" mod_name s) ss) ^ "?"
        in
        Printf.sprintf "Module `%s` does not export `%s`.%s" mod_name member hint

(** The replacement text for a qualified name that failed to resolve, when
    [qualified_error_msg] names exactly one: a misspelt module (`Lsit.map` ->
    `List.map`) or one misspelt member (`List.fodl` -> `List.fold`). *)
let qualified_fix (name : string) (env : env) : string option =
  match split_qualified name with
  | None -> None
  | Some (mod_name, member) ->
    if StrMap.mem mod_name env.local_mods || program_let_of name <> None then None
    else if Hashtbl.mem program_members mod_name then
      match
        Hashtbl.find_all program_members mod_name
        |> List.filter_map (fun (n, k) ->
            if k = Fn_member && program_member mod_name member = None
            && edit_distance (String.lowercase_ascii member) (String.lowercase_ascii n) <= 2
            then Some n else None)
        |> List.sort_uniq compare
      with
      | [ s ] -> Some (mod_name ^ "." ^ s)
      | _ -> None
    else
      match March_modules.Module_registry.ensure_loaded mod_name with
      | None ->
        Option.map (fun s -> s ^ "." ^ member) (suggest_module_name mod_name)
      | Some exports ->
        let open March_modules.Module_registry in
        if List.exists (fun e -> e.ex_name = member) exports.me_entries then None
        else
          match List.filter_map (fun e ->
              if e.ex_public
              && edit_distance (String.lowercase_ascii member)
                   (String.lowercase_ascii e.ex_name) <= 2
              then Some e.ex_name else None) exports.me_entries
                |> List.sort_uniq compare with
          | [ s ] -> Some (mod_name ^ "." ^ s)
          | _ -> None

(** All parent types of ctors in [env] that share [name] (multiple types may
    define the same variant). Returns list of type names (deduplicated).
    O(log n) — just a single map lookup on the ctor_info list. *)
let all_ctors_named (name : string) (env : env) : string list =
  match StrMap.find_opt name env.ctors with
  | None -> []
  | Some cis ->
    let seen = Hashtbl.create 4 in
    (* A top-level user type named like a base type shadows that type's
       constructors in its own file, as it did while the two were one
       [ci_type]: count the pair once ([Typecheck_nominal.display]). *)
    List.filter_map (fun ci ->
      let k = Typecheck_nominal.display ci.ci_type in
      if Hashtbl.mem seen k then None
      else begin Hashtbl.add seen k (); Some ci.ci_type end
    ) cis

(** Like [all_ctors_named], but returns (type_name, declaring_module) pairs
    without deduping by type_name alone — so two DIFFERENT modules' same-
    short-name colliding types (which share [ci_type]) are counted as
    distinct candidates. Used only by the genuinely-ambiguous-reference
    hard-error check below; [all_ctors_named]'s existing bare-type-name
    callers are untouched. *)
let all_ctor_candidates_named (name : string) (env : env) : (string * string) list =
  match StrMap.find_opt name env.ctors with
  | None -> []
  | Some cis ->
    let seen = Hashtbl.create 4 in
    List.filter_map (fun ci ->
        let key = (ci.ci_type, ci.ci_module) in
        if Hashtbl.mem seen key then None
        else begin Hashtbl.add seen key (); Some key end
      ) cis

(* ── Did-you-mean ranking (diagnostics-depth plan X8, tier 1) ──────────
   Every spelling suggestion (unknown variable, constructor, actor message,
   record field) goes through the same three steps:

   1. Spelling: keep the names within [spelling_max_dist] of the typo
      (case-insensitive edit distance <= 2, or <= 1/3 of the length), minus
      the compiler's own generated names ([is_generated_name]).
   2. Fit: compare each candidate's type with the type this position needs
      ([suggest_need], supplied by the caller) using [could_fit], a
      structural, read-only match in which an unresolved type variable is a
      wildcard.  Nothing is unified, so a suggestion never binds a variable
      and inference is identical with or without it.
   3. Rank by fit, then locality (the current module; other user code and
      the prelude; stdlib modules), then edit distance, then name.  When a
      candidate fits, only fitting candidates are shown; stdlib-module
      candidates are dropped when anything closer to home is in range. *)

(** What the position of an unknown name needs: its expected type (an
    annotation, a parameter, a constructor argument), or the pid of the
    [send(pid, _)] whose message the name is. *)
type suggest_need =
  | NeedType of ty
  | NeedSendTo of ty

(** Largest edit distance a spelling candidate may be from a typo of length
    [n]: 1 for names of up to 3 letters, otherwise 2, or a third of the
    length for long names. *)
let spelling_max_dist (n : int) : int =
  if n <= 3 then 1 else max 2 (n / 3)

(** Names the compiler generates and the user never wrote: desugar's
    [$]-mangled names ([greet$1]) and the session-state tokens
    [desugar_endpoints] generates per protocol role ([S_end],
    [S_send_Msg_Prod_Cons_1], …; constructor and type share the [S_] name,
    so a constructor is generated when both its name and its type start with
    [S_]). *)
let is_generated_name ?(ctor_type = "") (member : string) : bool =
  let s_prefixed x = String.length x > 2 && String.sub x 0 2 = "S_" in
  String.contains member '$'
  || (s_prefixed member && (ctor_type = "" || s_prefixed ctor_type))

(** Could [a] and [b] be the same type?  Structural and read-only: a type
    variable (or an error type) matches anything and nothing is bound, so
    this is safe on live inference types from an error path. *)
let rec could_fit (a : ty) (b : ty) : bool =
  match repr a, repr b with
  | (TVar _ | TError), _ | _, (TVar _ | TError) -> true
  | TLin (_, x), y | y, TLin (_, x) -> could_fit x y
  | TCon (na, aa), TCon (nb, ab) ->
    na = nb && List.length aa = List.length ab && List.for_all2 could_fit aa ab
  | TArrow (a1, r1), TArrow (a2, r2) -> could_fit a1 a2 && could_fit r1 r2
  | TTuple aa, TTuple ab ->
    List.length aa = List.length ab && List.for_all2 could_fit aa ab
  | TRecord fa, TRecord fb ->
    List.length fa = List.length fb
    && List.for_all2 (fun (na, ta) (nb, tb) -> na = nb && could_fit ta tb) fa fb
  | TNat x, TNat y -> x = y
  | _ -> false

(** A scheme's type with its quantified variables left as (wildcard) type
    variables: no instantiation, so no fresh variables are minted. *)
let scheme_body = function Mono t | Poly (_, _, t) -> t

(** [Some "A"] for an actor's generated message type [A_Msg]. *)
let actor_of_msg_type (t : string) : string option =
  let sfx = "_Msg" in
  let n = String.length t and k = String.length sfx in
  if n > k && String.sub t (n - k) k = sfx then Some (String.sub t 0 (n - k)) else None

(** Does constructor [ci] fit [need]?  [None] when the position says nothing
    (no need, or an unresolved expected type).  For [send(pid, _)] the
    candidate must be a message of an actor whose state could be the pid's
    (mirrors [check_send_target]: [DActor] binds the actor name to
    [Pid(state)]). *)
let ctor_fits_need (env : env) (ci : ctor_info) (need : suggest_need option) : bool option =
  match need with
  | None -> None
  | Some (NeedType t) ->
    (match repr t with
     | TVar _ | TError -> None
     | TCon (tn, _) -> Some (ci.ci_type = tn)
     | _ -> Some false)
  | Some (NeedSendTo pid_ty) ->
    if not ci.ci_is_actor_msg then Some false
    else
      (match repr pid_ty, actor_of_msg_type ci.ci_type with
       | TCon ("Pid", [pid_state]), Some actor ->
         let keys = actor :: (if ci.ci_module = "" then [] else [ci.ci_module ^ "." ^ actor]) in
         (match List.find_map (fun k ->
              match StrMap.find_opt k env.vars with
              | Some sch ->
                (match repr (scheme_body sch) with
                 | TCon ("Pid", [s]) -> Some s
                 | _ -> None)
              | None -> None) keys with
          | Some s -> Some (could_fit s pid_state)
          | None -> Some true)
       | _ -> Some true)

(** 0: the current module; 1: other user code and the prelude; 2: a stdlib
    module (a standard-library [.march] file declares it). *)
let module_locality =
  let memo : (string, bool) Hashtbl.t = Hashtbl.create 16 in
  fun (env : env) (m : string) ->
    if m <> "" && m = env.current_module then 0
    else if m = "" then 1
    else
      let is_std = match Hashtbl.find_opt memo m with
        | Some b -> b
        | None ->
          let b = (try March_modules.Module_registry.find_stdlib_file m <> None
                   with _ -> false) in
          Hashtbl.replace memo m b; b
      in
      if is_std then 2 else 1

(** Rank spelling candidates [(spelling, distance, fits, locality, payload)]:
    keep only the fitting ones when any fits, drop stdlib-module ones
    (locality 2) when anything else is left, then order by fit, locality,
    distance and spelling. *)
let rank_candidates (cands : (string * int * bool option * int * 'a) list)
  : (string * int * bool option * int * 'a) list =
  let fitting = List.filter (fun (_, _, f, _, _) -> f = Some true) cands in
  let cands = if fitting <> [] then fitting else cands in
  let near = List.filter (fun (_, _, _, l, _) -> l < 2) cands in
  let cands = if near <> [] then near else cands in
  let fit_rank = function Some true -> 0 | None -> 1 | Some false -> 2 in
  List.stable_sort (fun (n1, d1, f1, l1, _) (n2, d2, f2, l2, _) ->
      compare (fit_rank f1, l1, d1, n1) (fit_rank f2, l2, d2, n2)) cands

(** Fit of a candidate of type [cand_ty] to the expected type [need]. *)
let ty_fits_need (cand_ty : ty) (need : ty option) : bool option =
  match need with
  | None -> None
  | Some t ->
    (match repr t with
     | TVar _ | TError -> None
     | _ -> Some (could_fit cand_ty t))

(** Suggest a variable close to [name] from [env.vars], ranked by fit to the
    expected type [need].  Qualified names (Mod.member) are suggested by
    [qualified_error_msg]; operators are skipped (a one-letter `y` is one
    edit from `%`, which is no spelling of a variable). *)
let suggest_var_in_scope ?need (name : string) (env : env) : string option =
  let name_lo  = String.lowercase_ascii name in
  let max_dist = spelling_max_dist (String.length name) in
  let is_ident k =
    k <> "" && (match k.[0] with 'a'..'z' | 'A'..'Z' | '_' -> true | _ -> false) in
  let cands =
    StrMap.fold (fun k sch acc ->
        if String.contains k '.' || not (is_ident k) || is_generated_name k then acc
        else
          let d = edit_distance name_lo (String.lowercase_ascii k) in
          if d > 0 && d <= max_dist && d < String.length name then
            (k, d, ty_fits_need (scheme_body sch) need, 1, ()) :: acc
          else acc) env.vars []
  in
  match rank_candidates cands with
  | (k, _, _, _, ()) :: _ -> Some k
  | [] -> None

(** Suggest a field of [flds] close to [name], ranked by fit of the field's
    type to [need] (the type the access must produce, or the type of the
    value a record update assigns). *)
let suggest_field ?need (name : string) (flds : (string * ty) list) : string option =
  let name_lo  = String.lowercase_ascii name in
  let max_dist = spelling_max_dist (String.length name) in
  let cands = List.filter_map (fun (f, fty) ->
      let d = edit_distance name_lo (String.lowercase_ascii f) in
      if d > 0 && d <= max_dist && d < String.length name then Some (f, d, ty_fits_need fty need, 1, ())
      else None) flds in
  match rank_candidates cands with
  | (f, _, _, _, ()) :: _ -> Some f
  | [] -> None

(** Suggest constructors close to [name], ranked by fit to [need]; at most
    five.  Returns [(spelling, origin)], where origin reads "from type `T`",
    or "message of actor `A`" for an actor message (its type [A_Msg] is
    generated).  A qualified [Q.m] is matched against [Q]'s constructors
    only; a bare name against every constructor's last component. *)
let suggest_ctors ?need (name : string) (env : env) : (string * string) list =
  let qual, member = match split_qualified name with
    | Some (q, m) -> Some q, m
    | None -> None, name in
  let member_lo = String.lowercase_ascii member in
  let max_dist = spelling_max_dist (String.length member) in
  let seen = Hashtbl.create 8 in
  let cands =
    StrMap.fold (fun k cis acc ->
        let kq, km = match split_qualified k with
          | Some (q, m) -> Some q, m
          | None -> None, k in
        let in_scope = match qual with None -> true | Some q -> kq = Some q in
        let d = edit_distance member_lo (String.lowercase_ascii km) in
        if not in_scope || k = name || d > max_dist || d >= String.length member then acc
        else
          List.fold_left (fun acc ci ->
              let key = (km, ci.ci_type, ci.ci_module) in
              if is_generated_name ~ctor_type:ci.ci_type km || Hashtbl.mem seen key then acc
              else begin
                Hashtbl.add seen key ();
                (* A bare reference gets the bare spelling when that names
                   this same constructor; otherwise the qualified key. *)
                let display =
                  if qual = None
                  && (match StrMap.find_opt km env.ctors with
                      | Some cs -> List.exists (fun c ->
                          c.ci_type = ci.ci_type && c.ci_module = ci.ci_module) cs
                      | None -> false)
                  then km else k in
                (display, d, ctor_fits_need env ci need,
                 module_locality env ci.ci_module, ci) :: acc
              end) acc cis)
      env.ctors []
  in
  let origin (ci : ctor_info) =
    match ci.ci_is_actor_msg, actor_of_msg_type ci.ci_type with
    | true, Some a -> Printf.sprintf "message of actor `%s`" a
    | _ -> Printf.sprintf "from type `%s`" ci.ci_type in
  let shown = Hashtbl.create 8 in
  rank_candidates cands
  |> List.filter_map (fun (disp, _, _, _, ci) ->
      let line = (disp, origin ci) in
      if Hashtbl.mem shown line then None
      else (Hashtbl.add shown line (); Some line))
  |> List.filteri (fun i _ -> i < 5)

(** The one constructor [unknown_ctor_hint] suggests, when it suggests one. *)
let unknown_ctor_fix ?need (name : string) (env : env) : string option =
  match suggest_ctors ?need name env with
  | [ (k, _) ] -> Some k
  | _ -> None

(** A field-name guess's tier: a machine fix when no other field is as close
    a spelling ([cont] and [count] for `conut` are both one edit away), a
    guess otherwise. *)
let field_guess_tier (name : string) (flds : (string * 'a) list) (guess : string) =
  let d = edit_distance name guess in
  if List.exists (fun (f, _) -> f <> guess && edit_distance name f <= d) flds
  then March_errors.Errors.Maybe_incorrect
  else March_errors.Errors.Machine_applicable

(** The rest of an [unknown_constructor] error after its first sentence: a
    newline and the ranked suggestions, or why nothing is offered for a
    qualified name; empty for a bare name with no candidate in range. *)
let unknown_ctor_hint ?need (name : string) (env : env) : string =
  match suggest_ctors ?need name env with
  | [] ->
    (* A qualifier that owns constructors (an in-file or generated module the
       registry does not know) is no unknown module: say what is missing. *)
    (match split_qualified name with
     | Some (q, m)
       when StrMap.exists (fun k _ ->
           match split_qualified k with Some (kq, _) -> kq = q | None -> false)
           env.ctors ->
       Printf.sprintf "\n`%s` has no constructor `%s`." q m
     | Some _ -> "\n" ^ qualified_error_msg name env
     | None -> "")
  | [ (k, origin) ] -> Printf.sprintf "\nDid you mean `%s` (%s)?" k origin
  | cands ->
    "\nDid you mean one of:\n"
    ^ String.concat "\n"
        (List.map (fun (k, origin) -> Printf.sprintf "  • `%s` — %s" k origin) cands)

(* Binding a value name SHADOWS any same-named module fn for the direct-call
   arity check ([fn_arities], consulted at the EApp rule): a param/let/pattern
   binding named e.g. `f` must not have calls `f(x, y)` checked against a
   TOP-LEVEL `fn f`'s declared arity.  [fn_arities] is name-keyed and
   accumulates across modules, so without this removal a stdlib param like
   fold_left's `f : b -> a -> b` collides with ANY user/other-module `fn f`
   of a different arity — the false arity error is reported at the STDLIB
   span (silently filtered by bin/main.ml's is_user_file), the call is
   "recovered" as a PARTIAL application (peel), the enclosing fn's recursive
   call then hits an occurs failure (acc := elem -> acc), the type var is
   linked to TError, and the poisoned type_map lowers fold_left with a
   function-typed accumulator temp — the runaway "Monomorphization limit
   reached: List.fold_left > 512 specializations" ICE, plus TError-typed
   ('_err) stdlib values misclassified by codegen.  The env is functional,
   so the removal scopes exactly like the shadowing binding itself.  The few
   TOP-LEVEL fn (re)binding sites re-add the entry immediately after
   (module prebinds, check_decl's DFn rebind, check_fn's self-bind).
   Regression note: this fix (commit c6599af9) was lost in the PR #27/#38
   merge-conflict resolution and restored here. *)
(* [offer_labels] shadowing discipline (F5 residual, 2026-07-24 review fix):
   [offer_labels] links a NAME (e.g. `lbl` in `let (lbl, ch) = Chan.offer(...)`)
   to a session ref, keyed on the string alone — the same name-keying hazard
   [fn_arities] above is already guarded against.  `bind_var`/`bind_linear` are
   the two chokepoints EVERY binding construct funnels through (plain `let`,
   lambda/`fn` params, `match` pattern bindings all eventually call one of
   these) so rebinding a name here retires any stale [offer_labels] entry for
   it — otherwise `let lbl = :ok` after `let (lbl, ch) = Chan.offer(...)`
   would leave the OLD entry reachable by `List.assoc_opt "lbl"`, and
   `with_offer_refinement` would refine (and un-mark) an unrelated channel
   based on a label the peer never actually returned: the exact `Chan.offer`
   soundness hole the [SOfferPending] session state exists to close, just
   reached through a shadowed name instead of a bare missing `match`. *)
(* [local_fns] shadowing discipline (mirrors the [fn_arities]/[plain_let_names]
   removals above): [local_fns] marks a name as "genuinely the current
   module's own top-level fn" and the [EVar] Call-ref-recording hook
   (`forge search --callers`) trusts that membership check alone to decide
   whether a bare-name use is a real call to that top-level fn. Without
   retiring the entry here, a parameter or local `let` that shadows a
   top-level fn name (e.g. `fn wrapper(helper) do helper() end` when `helper`
   is also a top-level fn) would have its LOCAL variable's use misrecorded as
   a call to the shadowed top-level fn — a textual name match masquerading as
   a resolution-based one. *)
(** The stdlib-only builtin table. Documented and re-exported as
    [Typecheck_builtins.stdlib_only]; it lives here because [bind_var] below
    consults it and [Typecheck_builtins] depends on this module. *)
let stdlib_only_hand_written : (string * string) list =
    [ ("pid_of_int",
       "use `Actor.pid_from_int(n)` (a checked operation under `Actor.Introspect`)");
      ("actor_pid_indices", "use `Actor.list(cap)` (see `Actor.introspect`)");
      ("observe_query", "use the `Recon` module (see `Actor.introspect`)");
      ("__show_elem",
       "it is how the Prelude's List / Option / Result / tuple `Show` impls quote a String element; use `to_string`");
      ("observe_count_send", "remote sends are counted by `Node.send` itself");
      ("actor_inspect", "use `Actor.inspect_state(d, pid, timeout_ms)` (see `Actor.debug`)");
      ("actor_whereis", "use `Actor.whereis(cap, name)` (see `Actor.introspect`)");
      ("actor_registered", "use `Actor.registered(cap)` (see `Actor.introspect`)");
      (* DD step 6 (plan II.4.4): an epoch hold keeps its proc on an old code
         version; only the session runtime takes one. *)
      ("epoch_hold", "epoch holds are taken by `SessionNode` and generated session endpoints");
      ("epoch_release", "epoch holds are taken by `SessionNode` and generated session endpoints");
      (* D27: whether the running proc's epoch is draining; SessionNode reads
         it to end sessions at loop boundaries. *)
      ("epoch_draining", "session drains are decided by `SessionNode` (D27)");
      ("epoch_drain", "use `SessionNode.drain_epochs(io, soft_ms, hard_ms)`");
      ("epoch_hold_next_spawn", "epoch holds are taken by `SessionNode` and generated session endpoints");
      ("epoch_holds", "use `Session.epoch_holds_here()`");
      (* DD step-6 follow-up 1: a remote delivery's origin rides the mailbox
         node; only the cluster node's data reader stamps it and installs
         the DELIVERY_FAILED hook. *)
      ("delivery_origin_set", "remote delivery origins are stamped by `ClusterNode`");
      ("delivery_origin_clear", "remote delivery origins are stamped by `ClusterNode`");
      ("delivery_failed_watch", "the DELIVERY_FAILED hook is installed by `ClusterNode`");
      (* ocap phase 1: the capability check point (stdlib/authority.march). *)
      ("cap_check_raw", "use `Authority.check(kind, target)`");
      ("cap_layers", "use `Authority.check(kind, target)`");
      ("cap_set_launch", "use `Authority.check(kind, target)`");
      ("cap_save", "use `Authority.check(kind, target)`");
      ("cap_restore", "use `Authority.check(kind, target)`");
      ("cap_push", "use `Authority.check(kind, target)`");
      ("cap_enter", "use `Authority.check(kind, target)`");
      ("cap_grant_text", "use `Authority.check(kind, target)`");
      ("cap_cwd", "use `Process.cwd()`");
      ("cap_realpath", "use `Authority.check(kind, target)`");
      ("cap_launch_fail", "use `IO.eprintln` and `Process.exit`");
      (* ocap phase 7: the mock registry; user code writes `mock ... with ... do`. *)
      ("mock_register", "use a `mock SCOPE with HANDLER do ... end` block (test builds)");
      ("mock_lookup", "use a `mock SCOPE with HANDLER do ... end` block (test builds)");
      (* DD step 12a: runs a request line through the node's own reload-socket
         dispatch; only the control plane's Agent relays operator-signed lines. *)
      ("reload_request", "use `Control.relay_line(line)` (the control plane's Agent)");
      (* ocap phase 2 (Task 2): the handle-box primitives. A handle is an
         unforgeable reference to an opened resource; user code gets one only
         from a checked open in the stdlib. *)
      ("handle_new", "handles are made by their module's open functions");
      ("handle_enter", "handles are made by their module's open functions");
      ("handle_leave", "handles are made by their module's open functions");
      ("handle_close", "handles are made by their module's open functions");
      ("handle_detach", "handles are made by their module's open functions");
      ("handle_is_closed", "handles are made by their module's open functions");
      ("handle_aux", "handles are made by their module's open functions");
      (* ocap phase 2 (Task 4): the raw Int-descriptor file builtins added for
         File.Handle. New, so stdlib-only from the start: a guessed raw handle
         must not write or seek a file the program has open. *)
      ("file_open_write", "use `File.open_write(path, mode)`");
      ("file_write_handle", "use `File.write_to(h, data)` on a `File.Handle`");
      ("file_seek", "use `File.seek(h, offset)` on a `File.Handle`");
      ("file_flush", "use `File.close(h)` on a `File.Handle`, which flushes it");
      (* ocap phase 2 (Task 7): the raw directory-fd builtins behind
         File.Dir. A guessed Int fd must not open or list beneath a
         directory the program holds. *)
      ("dir_open", "use `File.open_dir(path)`");
      ("dir_open_write", "use `File.open_dir_write(path)`");
      ("file_open_at", "use `File.open_in(d, rel)` / `File.open_write_in(d, rel, mode)` on a `File.Dir`");
      ("dir_list_at", "use `File.list_in(d, rel)` on a `File.Dir`");
      (* ocap phase 2 (Task 10): every remaining raw Int-descriptor builtin
         behind a handle type. User code reaches files, sockets, TLS, UDP,
         WebSocket, the HTTP server and child processes through the handle
         API; a guessed descriptor number must reach nothing the program holds.
         The stdlib's own wrappers (and the cluster stack, whose fds are
         trusted plumbing) still call these. *)
      ("file_open", "use `File.open(path)`");
      ("file_read_line", "use `File.read_line(h)` on a `File.Handle`");
      ("file_read_chunk", "use `File.read_chunk(h, size)` on a `File.Handle`");
      ("file_close", "use `File.close(h)` on a `File.Handle`");
      ("csv_open", "use `Csv.each_row(path, delimiter, mode, f)` or `Csv.read_all(path, delimiter, mode)`");
      ("csv_next_row", "use `Csv.each_row(path, delimiter, mode, f)` or `Csv.read_all(path, delimiter, mode)`");
      ("csv_close", "use `Csv.each_row(path, delimiter, mode, f)` or `Csv.read_all(path, delimiter, mode)`");
      ("tcp_connect", "use `Socket.connect(host, port)`");
      ("tcp_connect_timeout", "use `Socket.connect_timeout(host, port, timeout_ms)`");
      ("tcp_send_all", "use `Socket.write(s, data)` on a `Socket`");
      ("tcp_recv_all", "use `Socket.recv(s, max_bytes)` on a `Socket`");
      ("tcp_recv_exact", "use `Socket.recv_exact(s, n)` on a `Socket`");
      ("tcp_recv_http", "use `HttpClient` (or `HttpTransport.request`)");
      ("tcp_recv_http_headers", "use `HttpClient` (or `HttpTransport.request`)");
      ("tcp_recv_chunked_frame", "use `HttpClient` (or `HttpTransport.request`)");
      ("tcp_recv_chunk", "use `Socket.recv(s, max_bytes)` on a `Socket`");
      ("tcp_recv_chunk_timeout", "use `Socket.recv_timeout(s, max_bytes, timeout_ms)` on a `Socket`");
      ("tcp_recv_timeout", "use `Socket.recv_deadline(s, max_bytes, timeout_ms)` on a `Socket`");
      ("tcp_set_recv_timeout", "use `Socket.set_recv_timeout(s, timeout_ms)` on a `Socket`");
      ("tcp_peer_addr", "use `Socket.peer_addr(s)` on a `Socket`");
      ("tcp_shutdown", "use `Socket.close(s)` on a `Socket`");
      ("tcp_close", "use `Socket.close(s)` on a `Socket` (or `Socket.close_listener(l)`)");
      ("tcp_listen", "use `Socket.listen(port)`");
      ("tcp_accept", "use `Socket.accept(l)` on a `Listener`");
      ("tcp_accept_timeout", "use `Socket.accept_timeout(l, timeout_ms)` on a `Listener`");
      ("tcp_local_port", "use `Socket.local_port(l)` on a `Listener`");
      ("udp_open", "use `Udp.open(host, port)` or `Udp.open_with(host, port, opts)`");
      ("udp_resolve", "use `Udp.resolve(host, port)`");
      ("udp_addr_to_string", "use `Udp.addr_to_string(a)`");
      ("udp_connect", "use `Udp.connect(sock, addr)` on a `Udp.UdpSocket`");
      ("udp_close", "use `Udp.close(sock)` on a `Udp.UdpSocket`");
      ("udp_local_addr", "use `Udp.local_addr(sock)` on a `Udp.UdpSocket`");
      ("udp_stats", "use `Udp.stats(sock)` on a `Udp.UdpSocket`");
      ("udp_send_batch", "use `Udp.send_batch(sock, addr, payloads)` on a `Udp.UdpSocket`");
      ("udp_send_many", "use `Udp.send_many(sock, pairs)` on a `Udp.UdpSocket`");
      ("udp_recv_batch", "use `Udp.recv_batch(sock, max_msgs, max_size, timeout_ms)` on a `Udp.UdpSocket`");
      ("quic_listen", "use `Quic.listen(host, port, identity, config)`");
      ("quic_connect", "use `Quic.connect(host, port, trust, config)`");
      ("quic_accept", "use `Quic.accept(endpoint, timeout_ms)`");
      ("quic_local_port", "use `Quic.local_port(endpoint)`");
      ("quic_close_endpoint", "use `Quic.close_endpoint(endpoint, drain_ms)`");
      ("quic_open", "use `Quic.open_bi(conn, timeout_ms)`");
      ("quic_accept_stream", "use `Quic.accept_bi(conn, timeout_ms)`");
      ("quic_conn_info", "use `Quic.peer_addr(conn)`");
      ("quic_stats", "use `Quic.stats(conn)`");
      ("quic_close", "use `Quic.close(conn, code, reason)`");
      ("quic_write", "use `Quic.write(stream, data, timeout_ms)`");
      ("quic_finish", "use `Quic.finish(stream)`");
      ("quic_reset", "use `Quic.reset(stream, code)`");
      ("quic_read", "use `Quic.read(stream, max_bytes, timeout_ms)`");
      ("quic_stop", "use `Quic.stop(stream, code)`");
      ("tls_client_ctx", "use `Tls.client_ctx(config)`");
      ("tls_server_ctx", "use `Tls.server_ctx(config)`");
      ("tls_connect", "use `Tls.connect(s, ctx, hostname)` on a `Socket`");
      ("tls_accept", "use `Tls.accept(s, ctx)` on a `Socket`");
      ("tls_read", "use `Tls.read(conn, max_bytes)` on a `Tls.TlsConn`");
      ("tls_read_timeout", "use `Tls.read_timeout(conn, max_bytes, timeout_ms)` on a `Tls.TlsConn`");
      ("tls_write", "use `Tls.write(conn, data)` on a `Tls.TlsConn`");
      ("tls_close", "use `Tls.close(conn)` on a `Tls.TlsConn`");
      ("tls_ctx_free", "use `Tls.ctx_free(ctx)` on a `Tls.TlsCtx`");
      ("tls_negotiated_alpn", "use `Tls.negotiated_alpn(conn)` on a `Tls.TlsConn`");
      ("tls_peer_cn", "use `Tls.peer_cn(conn)` on a `Tls.TlsConn`");
      ("tls_ctx_set_groups", "use `Tls.set_groups(ctx, groups)` on a `Tls.TlsCtx`");
      ("tls_negotiated_group", "use `Tls.negotiated_group(conn)` on a `Tls.TlsConn`");
      ("tls_pq_available", "use `Tls.post_quantum_available()`");
      ("ws_recv", "use `WebSocket.recv(socket)` on a `WebSocket.WsSocket`");
      ("ws_send", "use `WebSocket.send_frame(socket, frame)` on a `WebSocket.WsSocket`");
      ("ws_send_queued", "use `WebSocket.send_queued(socket, frame)` on a `WebSocket.WsSocket`");
      ("ws_abort", "use `WebSocket.abort(socket, code, reason)` on a `WebSocket.WsSocket`");
      ("ws_select", "use `WebSocket.select(socket, timeout_ms)` on a `WebSocket.WsSocket`");
      ("http_server_spawn_n", "use `HttpServer.spawn_n(server, n)`");
      ("http_server_wait", "use `HttpServer.wait_for(handle)`");
      ("http_server_plain_listener", "use `HttpServer.plain_listener(server, port, plugs)`");
      ("http_server_add_listener", "use `HttpServer.listener(server, port, transport, protocols)`");
      ("http_conn_is_tls", "use `HttpServer.scheme(conn)`");
      ("http_conn_version", "use `HttpServer.http_version(conn)`");
      ("http_conn_peer", "use `HttpServer.peer_addr(conn)`");
      ("http_send_early_hints", "use `HttpServer.send_early_hints(conn, headers)`");
      ("process_spawn_async", "use `Process.spawn_async(command, args)`");
      ("process_read_line", "use `Process.read_line(p)` on a `Process`");
      ("process_write", "use `Process.write(p, data)` on a `Process`");
      ("process_kill_proc", "use `Process.kill(p)` on a `Process`");
      ("process_wait_proc", "use `Process.wait_proc(p)` on a `Process`");
      (* ocap phase 4 (Task 9): the last HttpServer opens, now that their
         wrappers run Authority.check before the raw builtin. *)
      ("http_server_listen", "use `HttpServer.listen(server)`");
      ("http_server_bind_host", "use `HttpServer.bind_host(host)`") ]

let stdlib_only : (string * string) list ref =
  (* ocap phase 4 (Task 8): every gated capability operation
     ([Cap_ops.gated]) is stdlib-only too. Its stdlib entry point runs
     [Authority.check] before the raw builtin, which a direct call would
     skip. [Cap_ops.shadowed_by_stdlib] are left alone, and a row already in
     the hand-written list keeps its hint. *)
  ref (stdlib_only_hand_written
       @ List.filter_map (fun (n, _) ->
           if List.mem n March_caps.Cap_ops.shadowed_by_stdlib
              || List.mem_assoc n stdlib_only_hand_written
           then None
           else Option.map (fun h -> (n, h)) (March_caps.Cap_ops.stdlib_only_hint n))
         March_caps.Cap_ops.gated)


(* [gated_shadowed] bookkeeping shared by every binding funnel: a rebinding
   of a stdlib-only builtin's name is what makes a later reference resolve
   to something other than the builtin. *)
let note_gated_rebind name set =
  if List.mem_assoc name !stdlib_only then StringSet.add name set
  else set

let binder_spans_with name span env =
  match span with
  | Some sp -> StrMap.add name sp env.binder_spans
  | None -> StrMap.remove name env.binder_spans

let bind_var ?span name sch env =
  { env with vars = StrMap.add name sch env.vars;
             gated_shadowed = note_gated_rebind name env.gated_shadowed;
             fn_arities = StrMap.remove name env.fn_arities;
             plain_let_names = StringSet.remove name env.plain_let_names;
             binder_spans = binder_spans_with name span env;
             lambda_arities = StrMap.remove name env.lambda_arities;
             fn_aliases = StrMap.remove name env.fn_aliases;
             local_fns = StrMap.remove name env.local_fns;
             offer_labels = List.filter (fun (n, _) -> n <> name) env.offer_labels }

let bind_vars bindings env =
  List.fold_left (fun e (n, s) -> bind_var n s e) env bindings

(** Extend env with a new linear/affine variable. *)
let bind_linear ?span name lin ty env =
  let le = { le_name = name; le_lin = lin; le_used = ref false; le_first_use = ref None;
             le_pending = None; le_dup = ref None; le_mixed = ref None;
             le_where = ref []; le_exit = ref []; le_poisoned = ref false } in
  { env with
    vars = StrMap.add name (Mono ty) env.vars;
    gated_shadowed = note_gated_rebind name env.gated_shadowed;
    fn_arities = StrMap.remove name env.fn_arities;
    plain_let_names = StringSet.remove name env.plain_let_names;
    binder_spans = binder_spans_with name span env;
    lin  = le :: env.lin;
    offer_labels = List.filter (fun (n, _) -> n <> name) env.offer_labels }

(** Bind a parameter whose type [ty] is still an unbound variable: an ordinary
    binding plus a pending linear entry, judged when the scope closes. *)
let bind_pending ?span name ty env =
  let le = { le_name = name; le_lin = Ast.Unrestricted; le_used = ref false;
             le_first_use = ref None; le_pending = Some ty; le_dup = ref None;
             le_mixed = ref None; le_where = ref []; le_exit = ref []; le_poisoned = ref false } in
  { (bind_var ?span name (Mono ty) env) with lin = le :: env.lin }

(* =================================================================
   §8  Generalization and instantiation
   ================================================================= *)

(** [generalize level ty] quantifies all [Unbound] vars at a level
    strictly greater than [level].  Called after leaving a let-binding
    level to achieve let-polymorphism.

    The returned [Poly] scheme uses freshly-allocated [TVar] refs for
    each quantified variable.  This breaks aliasing between the scheme
    and any mutable [TVar] refs still held by other parts of the program
    (e.g. forward-reference placeholders shared with mutually-recursive
    functions processed later in pass 2).  Without the copy, a later
    function body can unify the original TVar — silently corrupting an
    already-stored Poly scheme and causing the second call site to see a
    monomorphized type instead of a fresh instantiation. *)
let generalize level ty =
  let ids = ref [] in
  let rec collect t = match repr t with
    | TVar r ->
      (match !r with
       | Unbound (id, l) when l > level ->
         if not (List.mem id !ids) then ids := id :: !ids
       | _ -> ())
    | TCon   (_, args)   -> List.iter collect args
    | TArrow (a, b)      -> collect a; collect b
    | TTuple ts          -> List.iter collect ts
    | TRecord flds       -> List.iter (fun (_, t) -> collect t) flds
    | TLin   (_, t)      -> collect t
    | TNatOp (_, a, b)   -> collect a; collect b
    | TChan  _           -> ()   (* session_ty has no polymorphic variables *)
    | TRefine (base, _, _) -> collect base  (* unreachable: repr strips it *)
    | TNat _ | TError    -> ()
  in
  collect ty;
  if !ids = [] then Mono ty
  else begin
    (* Allocate fresh, isolated TVar refs for each quantified id.
       Level 0 is used so these sentinel refs are never themselves
       generalized or lowered by occurs-check level adjustments. *)
    let refresh = List.map (fun id -> (id, ref (Unbound (id, 0)))) !ids in
    let rec copy t =
      (* Preserve a refinement wrapper through generalization so the predicate
         survives into the scheme; only the base is copied. *)
      match t with
      | TRefine (base, b, p) -> TRefine (copy base, b, p)
      | _ ->
      match repr t with
      | TVar r ->
        (match !r with
         | Unbound (id, _) ->
           (match List.assoc_opt id refresh with
            | Some new_r -> TVar new_r
            | None -> t)
         | Link _ -> assert false)  (* repr always resolves links *)
      | TCon   (n, args)   -> TCon   (n, List.map copy args)
      | TArrow (a, b)      -> TArrow (copy a, copy b)
      | TTuple ts          -> TTuple (List.map copy ts)
      | TRecord flds       -> TRecord (List.map (fun (n, t) -> (n, copy t)) flds)
      | TLin   (l, t)      -> TLin   (l, copy t)
      | TNatOp (op, a, b)  -> TNatOp (op, copy a, copy b)
      | TChan  _           -> t   (* session_ty has no polymorphic variables *)
      | TRefine (base, _, _) -> copy base  (* unreachable: a behind-a-link refinement, repr-stripped *)
      | TNat _ | TError    -> t
    in
    Poly (!ids, [], copy ty)
  end

(** The variable a record type still is, seen through [linear]/[affine]. *)
let rec unknown_record_var t = match repr t with
  | TVar r -> Some r
  | TLin (_, inner) -> unknown_record_var inner
  | _ -> None

(** The fields asked so far of a record whose type is still a variable
    ([env.pending_fields]), sorted by name. *)
let unknown_record_fields env t =
  match unknown_record_var t with
  | None -> []
  | Some r ->
    List.filter_map (fun n ->
        match unknown_record_var n.need_rec with
        | Some r' when r' == r -> Some (n.need_name, n.need_ty)
        | _ -> None) !(env.pending_fields)
    |> List.sort_uniq (fun (a, _) (b, _) -> String.compare a b)

(** Interfaces whose use-site constraint on a type variable a function is
    about to generalize is carried into that function's scheme, so the
    function's own callers are checked.  Only [Hash]: a hashing call on a key
    type with no [Hash] impl runs interpreted (structural fallback) but
    cannot be compiled, so an unannotated generic wrapper such as
    `fn add(m, k) do HashMap.put(m, k, 1) end` used to defer the error from
    [--check] to [--compile].  Other interfaces keep the old rule: a
    constraint on a variable the function generalizes is dropped unless its
    `when` clause states it. *)
let inferred_scheme_ifaces = [ "Hash" ]

(** [lift_pending_constraints env level sch] adds to [sch] each pending
    constraint of an [inferred_scheme_ifaces] interface whose type is a
    variable [sch] quantifies (one above [level]).  The constraint stays
    pending too; [discharge_constraints] skips it while it is a variable,
    and each instantiation of the scheme re-raises it on the caller's type.
    The constraint keeps the body's own variable: [instantiate] substitutes
    by id, which [generalize]'s fresh copies share. *)
let lift_pending_constraints env level sch =
  match sch with
  | Mono _ -> sch
  | Poly (ids, cs, t) ->
    let rec var_id ty = match repr ty with
      | TLin (_, inner) -> var_id inner
      | TVar { contents = Unbound (id, l) } when l > level && List.mem id ids ->
        Some id
      | _ -> None
    in
    let key = function
      | CInterface (n, ty) -> Option.map (fun id -> (n, id)) (var_id ty)
      | _ -> None
    in
    let seen = ref (List.filter_map key cs) in
    let lifted = List.filter_map (fun (c, _) ->
        match c with
        | CInterface (n, ty) when List.mem n inferred_scheme_ifaces ->
          (match var_id ty with
           | Some id when not (List.mem (n, id) !seen) ->
             seen := (n, id) :: !seen;
             Some (CInterface (n, ty))
           | _ -> None)
        | _ -> None) !(env.pending_constraints)
    in
    (* The fields the body needs of a record that is one of [ids].  A field's
       type may mention a variable the function's own type does not (`{ r with
       xs: [] }`), which is then quantified too. *)
    let extra = ref [] in
    let rec quantify ty = match repr ty with
      | TVar { contents = Unbound (id, l) } ->
        if l > level && not (List.mem id ids || List.mem id !extra) then
          extra := id :: !extra
      | TVar _ | TNat _ | TError | TChan _ | TRefine _ -> ()
      | TCon (_, ts) | TTuple ts -> List.iter quantify ts
      | TArrow (a, b) | TNatOp (_, a, b) -> quantify a; quantify b
      | TRecord flds -> List.iter (fun (_, t) -> quantify t) flds
      | TLin (_, t) -> quantify t
    in
    let fields = List.filter_map (fun n ->
        match var_id n.need_rec with
        | Some id when not (List.exists (function
            | CField (r, f, _) -> f = n.need_name && var_id r = Some id
            | _ -> false) cs) ->
          quantify n.need_ty;
          Some (CField (n.need_rec, n.need_name, n.need_ty))
        | _ -> None) !(env.pending_fields)
    in
    if lifted = [] && fields = [] then sch
    else Poly (ids @ List.rev !extra, cs @ List.rev lifted @ fields, t)

(** [t] with each variable whose id [subst] maps replaced by its image.  A
    refinement wrapper is kept, so a call site still sees the predicate on the
    parameter type. *)
let rec subst_vars (subst : (int * ty) list) t =
  let go = subst_vars subst in
  match t with
  | TRefine (base, b, p) -> TRefine (go base, b, p)
  | _ ->
    match repr t with
    | TVar r ->
      (match !r with
       | Unbound (id, _) -> Option.value ~default:t (List.assoc_opt id subst)
       | Link _ -> assert false (* repr always follows links; this is unreachable *))
    | TCon   (n, args)   -> TCon   (n, List.map go args)
    | TArrow (a, b)      -> TArrow (go a, go b)
    | TTuple ts          -> TTuple (List.map go ts)
    | TRecord flds       -> TRecord (List.map (fun (n, t) -> (n, go t)) flds)
    | TLin   (l, t)      -> TLin   (l, go t)
    | TNatOp (op, a, b)  -> TNatOp (op, go a, go b)
    | TChan  _           -> t   (* session_ty has no polymorphic variables *)
    | TRefine (base, _, _) -> go base  (* unreachable: a behind-a-link refinement, repr-stripped *)
    | TNat _ | TError    -> t

(** Raise the constraints [cs] of a scheme, instantiated by [subst], on
    behalf of the use at [site]. *)
let push_scheme_constraints env ~site subst cs =
  let inst = subst_vars subst in
  List.iter (function
      | CField (r, need_name, t) ->
        env.pending_fields :=
          { need_rec = inst r; need_name; need_ty = inst t;
            need_site = site; need_read = false }
          :: !(env.pending_fields)
      | c ->
        let c = match c with
          | CNum t -> CNum (inst t)
          | CAdd t -> CAdd (inst t)
          | COrd t -> COrd (inst t)
          | CInterface (n, t) -> CInterface (n, inst t)
          | CADTBound (n, t) -> CADTBound (n, inst t)
          | CTNatBound t -> CTNatBound (inst t)
          | CField _ -> c in
        env.pending_constraints := (c, site) :: !(env.pending_constraints))
    (List.rev cs)

(** [instantiate_known ~skip level env sch] replaces each quantified variable
    in [sch] with a fresh unification variable at [level].  Any class
    constraints carried by [sch], after the first [skip], are instantiated
    and appended to [env.pending_constraints] so they can be discharged at the
    enclosing declaration boundary. *)
let instantiate_known ?use_span ?use_name ?(skip = 0) level env = function
  | Mono ty -> ty
  | Poly (ids, cs, ty) ->
    let subst = List.map (fun id -> (id, fresh_var level)) ids in
    let site = match use_span, use_name with
      | Some cs_span, Some cs_name -> Some { cs_span; cs_name }
      | _ -> None
    in
    push_scheme_constraints env ~site subst
      (if skip = 0 then cs else List.filteri (fun i _ -> i >= skip) cs);
    (* A1 witnesses: record the scheme (deduped by ids) and, if this call
       site supplied a span, the instantiation's type-argument vector. The
       fresh vars in `subst` are ordinary unification vars; they resolve
       through repr after the module solves, so store them as-is and let the
       emitter deep-repr them at serialization time. *)
    Hashtbl.replace env.scheme_witnesses ids (cs, ty);
    (match use_span with
     | Some sp -> Hashtbl.replace env.inst_witnesses sp (ids, List.map snd subst)
     | None -> ());
    (match use_span, use_name with
     | Some sp, Some name ->
       Hashtbl.replace env.linear_generic_uses sp
         (name, ids, List.map snd subst, ty, env.trusted_linear_body)
     | _ -> ());
    subst_vars subst ty

(* =================================================================
   Early uses: a use of a function checked before the function's type is
   final (specs/lang/core-march-types.md §2.5).

   Every function has one [early_fn] for the length of a check, reached from
   the scheme it is pre-bound to.  A use of it before its type is final gets
   an instance OF ITS OWN and is remembered here; [Typecheck.settle_early]
   compares each one with the definition once that is known, and generalizes a
   function whose type rests on such a use only after the use is settled, with
   the whole recursive group it belongs to.
   ================================================================= *)

(** The level of a variable that stands for a part of a function's type that
    is not known yet.  Above 0, so the function that used it can still be
    generalized over it once it is settled; below the level of every body, so
    nothing generalizes over it before. *)
let open_level = 1

type early_state =
  | Unchecked              (** the definition has not been reached *)
  | Checking of ty         (** its body is being checked; the type recursion sees *)
  | Open of scheme         (** checked, but its type rests on uses not settled yet:
                               the variables at [open_level] are still to be found *)
  | Closed of scheme       (** final *)

(** What an annotation says about a function before its body is checked. *)
type early_shape =
  | Declared of scheme     (** every parameter and the result are annotated *)
  | Partly of scheme       (** the arity and the annotated parts; the rest is unknown *)

type early_fn = {
  ef_name   : string;
  ef_module : string;            (** the path it is defined under *)
  ef_def    : Ast.fn_def option; (** [None] for a module-level [let] *)
  ef_span   : Ast.span;
  ef_ph     : ty;                (** the variable it is pre-bound to *)
  mutable ef_prebound : scheme option;  (** the scheme pass 1 read off its annotations,
                                        for other modules ([prebind_fn_scheme]) *)
  mutable ef_state    : early_state;
  mutable ef_uses     : early_use list;   (** early uses OF it *)
  mutable ef_deps     : early_use list;   (** early uses its own body made *)
  mutable ef_on_close : (unit -> unit) option;
}

and early_use = {
  eu_span   : Ast.span option;
  eu_name   : string;
  eu_ty     : ty;
  eu_env    : env;
  eu_target : early_fn;
  eu_owner  : early_fn option;   (** the function or [let] whose body it is in *)
  mutable eu_skip : int;         (** how many of the target's constraints it has raised *)
  mutable eu_args : Ast.span list; (** the arguments, when it is a call *)
  mutable eu_done : bool;
}

type early_table = {
  et_by_id  : (int, early_fn) Hashtbl.t;
  et_by_key : (string * Ast.span, early_fn) Hashtbl.t;
  mutable et_owner      : early_fn option;
  mutable et_open       : early_fn list;
  mutable et_unsettled  : int;
  mutable et_last       : early_use option;
  mutable et_covered    : (string * scheme * (int * Ast.span) option) list;
                           (** what the entry module's own functions cover: the name, and
                               the builtin or interface method it meant before
                               ([Typecheck.with_stdlib_names]) *)
  mutable et_later      : (ty * (unit -> unit)) list;
                           (** judgements that wait for a type an early use gives *)
}

let new_early_table () =
  { et_by_id = Hashtbl.create 256; et_by_key = Hashtbl.create 256; et_owner = None;
    et_open = []; et_unsettled = 0; et_last = None; et_later = []; et_covered = [] }

(** This check's table; [Typecheck.check_module_core] installs a fresh one. *)
let early : early_table ref = ref (new_early_table ())

(** The type [f]'s annotations give it, wired to [surface_ty]'s reading by
    [Typecheck]. *)
let early_shape_of : (env -> early_fn -> early_shape) ref =
  ref (fun _ _ -> Partly (Mono (fresh_var 0)))

let early_register_scheme f = function
  | Mono (TVar { contents = Unbound (id, _) }) | Poly (id :: _, _, _) ->
    Hashtbl.replace !early.et_by_id id f
  | _ -> ()

(** The [early_fn] of the function [name] defined at [span] in module [path],
    made on first request.  The span tells an entry module's `f` from the `f`
    of a nested module that shares the entry's name. *)
let early_fn ~path ~name ~span def =
  let key = (path ^ "." ^ name, span) in
  match Hashtbl.find_opt !early.et_by_key key with
  | Some f -> f
  | None ->
    let ph = fresh_var 0 in
    let f = { ef_name = name; ef_module = path; ef_def = def; ef_span = span; ef_ph = ph;
              ef_prebound = None; ef_state = Unchecked; ef_uses = []; ef_deps = [];
              ef_on_close = None } in
    Hashtbl.replace !early.et_by_key key f;
    early_register_scheme f (Mono ph);
    f

let early_fn_of_scheme sch =
  match sch with
  | Mono (TVar { contents = Unbound (id, _) }) | Poly (id :: _, _, _) ->
    Hashtbl.find_opt !early.et_by_id id
  | _ -> None

(** What a name bound to [sch] is bound to now: an [early_fn]'s final scheme
    once it has one, else [sch]. *)
let early_resolve sch =
  match early_fn_of_scheme sch with
  | Some { ef_state = Closed s; _ } -> s
  | _ -> sch

(** The unbound variables above level 0 in [tys], outside [except]. *)
let open_vars ?(except = []) tys =
  let acc = ref [] in
  let rec go t = match repr t with
    | TVar { contents = Unbound (id, l) } ->
      if l > 0 && not (List.mem id except || List.mem id !acc) then acc := id :: !acc
    | TVar _ | TChan _ | TNat _ | TError -> ()
    | TCon (_, ts) | TTuple ts -> List.iter go ts
    | TArrow (a, b) | TNatOp (_, a, b) -> go a; go b
    | TRecord flds -> List.iter (fun (_, t) -> go t) flds
    | TLin (_, t) | TRefine (t, _, _) -> go t in
  List.iter go tys;
  List.rev !acc

let constraint_types = function
  | CNum t | CAdd t | COrd t | CInterface (_, t) | CADTBound (_, t) | CTNatBound t -> [ t ]
  | CField (r, _, t) -> [ r; t ]

let scheme_open_vars = function
  | Mono t -> open_vars [ t ]
  | Poly (ids, cs, t) -> open_vars ~except:ids (t :: List.concat_map constraint_types cs)

(** Remember a use of [f], whose type is not final, and return its type.
    Each use gets its own copy of the parts still unknown, so two early uses
    of a generic function can differ; they sit at [open_level] (level 0 when
    no function or [let] owns the use: nothing will be generalized over it). *)
let use_early ?use_span ?use_name level env (f : early_fn) =
  let site = match use_span, use_name with
    | Some cs_span, Some cs_name -> Some { cs_span; cs_name }
    | _ -> None in
  let unknown = if !early.et_owner = None then 0 else open_level in
  let copy ~bound sch =
    let ids, cs, t = match sch with Mono t -> ([], [], t) | Poly (ids, cs, t) -> (ids, cs, t) in
    let subst =
      List.map (fun id -> (id, fresh_var bound)) ids
      @ List.map (fun id -> (id, fresh_var unknown)) (scheme_open_vars sch) in
    push_scheme_constraints env ~site subst cs;
    (subst_vars subst t, List.length cs) in
  (* A signature that says everything comes first, also once the function has
     been checked: its own type may still wait for its group. *)
  let ty, eu_skip = match !early_shape_of env f, f.ef_state with
    | Declared sch, _ | Partly _, Open sch -> copy ~bound:level sch
    | Partly sch, _ -> copy ~bound:unknown sch in
  let u = { eu_span = use_span; eu_name = Option.value ~default:f.ef_name use_name;
            eu_ty = ty; eu_env = env; eu_target = f; eu_owner = !early.et_owner;
            eu_skip; eu_args = []; eu_done = false } in
  f.ef_uses <- u :: f.ef_uses;
  (match u.eu_owner with Some o -> o.ef_deps <- u :: o.ef_deps | None -> ());
  !early.et_unsettled <- !early.et_unsettled + 1;
  !early.et_last <- Some u;
  ty

(** Give the early use that is the callee at [callee], if there is one, the
    call's argument spans, so a mismatch found when it is settled can point at
    the argument. *)
let note_early_args ~callee args =
  match !early.et_last with
  | Some u when u.eu_span = Some callee -> u.eu_args <- args
  | _ -> ()

(** The type of one use of a name bound to [sch]: a fresh instance, or, for a
    function whose type is not final, [use_early]'s. *)
let instantiate ?use_span ?use_name level env sch =
  match early_fn_of_scheme sch with
  | None -> instantiate_known ?use_span ?use_name level env sch
  | Some { ef_state = Closed s; _ } -> instantiate_known ?use_span ?use_name level env s
  | Some { ef_state = Checking t; _ } -> t
  | Some f -> use_early ?use_span ?use_name level env f
