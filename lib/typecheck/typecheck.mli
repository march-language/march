(** Bidirectional Hindley-Milner type inference, plus the checks layered on
    top of it: linearity, exhaustiveness, capabilities and effect ceilings,
    session-type projection, panic/pure/deterministic surfaces, and tail-call
    enforcement.

    The type language ([ty], [scheme], [env] and friends) is the module's real
    contract — TIR lowering, the LSP, the REPL and the search index all read
    it — so it stays fully visible here, along with the [check_module*] family
    the drivers call and the pretty-printers everything shares.

    Inference itself is deliberately closed. [unify], [instantiate_ctor],
    [infer_pattern], [check_exhaustiveness], the capability walkers and the
    several hundred helpers behind them are not exported: they are mutually
    recursive, they read and write module-level state, and calling one from
    outside a [check_module] run would see that state half-built. Reach for
    [check_module_with_env] or one of its siblings instead, and if something
    here really must become public, widen this file on purpose.

    Since Phase 6 of the file decomposition (2026-08-26) and Target B of its
    follow-up (2026-08-27) much of what this interface fronts is no longer
    defined in [typecheck.ml]: the type language and the AST walkers are
    [Typecheck_types], the environment is [Typecheck_env], the builtin tables
    are [Typecheck_builtins], exhaustiveness is [Typecheck_exhaustive], the
    capability / [needs] checker is [Typecheck_caps], tail-call enforcement is
    [Typecheck_tailcall], unification and surface-type conversion are
    [Typecheck_unify], session-type projection is [Typecheck_session],
    declaration dependency ordering is [Typecheck_reorder], and the
    module-level [cap] checkers with their panic-surface tables are
    [Typecheck_modcaps].
    Each is [include]d back into [Typecheck] at the position its band used to
    occupy, so THIS file remains the single contract and nothing below moved,
    was renamed or changed meaning — including the mutable cells
    ([_counter], [_record_names], [stdlib_source_files], [cap_strict_ceiling]),
    which [include] aliases rather than copies. When you need a name that is
    not here, widen this file rather than reaching for the sibling module
    directly. *)

module Ast = March_ast.Ast
module Err = March_errors.Errors
module StringSet :
  sig
    type elt = String.t
    type t = Set.Make(String).t
    val empty : t
    val add : elt -> t -> t
    val singleton : elt -> t
    val remove : elt -> t -> t
    val union : t -> t -> t
    val inter : t -> t -> t
    val disjoint : t -> t -> bool
    val diff : t -> t -> t
    val cardinal : t -> int
    val elements : t -> elt list
    val min_elt : t -> elt
    val min_elt_opt : t -> elt option
    val max_elt : t -> elt
    val max_elt_opt : t -> elt option
    val choose : t -> elt
    val choose_opt : t -> elt option
    val find : elt -> t -> elt
    val find_opt : elt -> t -> elt option
    val find_first : (elt -> bool) -> t -> elt
    val find_first_opt : (elt -> bool) -> t -> elt option
    val find_last : (elt -> bool) -> t -> elt
    val find_last_opt : (elt -> bool) -> t -> elt option
    val iter : (elt -> unit) -> t -> unit
    val fold : (elt -> 'acc -> 'acc) -> t -> 'acc -> 'acc
    val map : (elt -> elt) -> t -> t
    val filter : (elt -> bool) -> t -> t
    val filter_map : (elt -> elt option) -> t -> t
    val partition : (elt -> bool) -> t -> t * t
    val split : elt -> t -> t * bool * t
    val is_empty : t -> bool
    val mem : elt -> t -> bool
    val equal : t -> t -> bool
    val compare : t -> t -> int
    val subset : t -> t -> bool
    val for_all : (elt -> bool) -> t -> bool
    val exists : (elt -> bool) -> t -> bool
    val to_list : t -> elt list
    val of_list : elt list -> t
    val to_seq_from : elt -> t -> elt Seq.t
    val to_seq : t -> elt Seq.t
    val to_rev_seq : t -> elt Seq.t
    val add_seq : elt Seq.t -> t -> t
    val of_seq : elt Seq.t -> t
  end
type reason =
    RAnnotation of Ast.span
  | RFnReturn of string * Ast.span
  | RFnArg of Ast.span * int
  | RMatchArm of Ast.span
  | RLetBind of Ast.span
  | RBuiltin of string
  | RBecause of reason * string
type ty =
    TCon of string * ty list
  | TVar of tvar ref
  | TArrow of ty * ty
  | TTuple of ty list
  | TRecord of (string * ty) list
  | TLin of Ast.linearity * ty
  | TNat of int
  | TNatOp of Ast.nat_op * ty * ty
  | TChan of session_ty ref
  | TError
  | TRefine of ty * string * Ast.expr
and session_ty =
    SSend of ty * session_ty
  | SRecv of ty * session_ty
  | SChoose of (string * session_ty) list
  | SOffer of (string * session_ty) list
  | SOfferPending of (string * session_ty) list
  | SEnd
  | SRec of string * session_ty
  | SVar of string
  | SError
  | SMSend of string * ty * session_ty
  | SMRecv of string * ty * session_ty
and tvar = Unbound of int * int | Link of ty
type constraint_ =
    CNum of ty
  | CAdd of ty
  | COrd of ty
  | CInterface of string * ty
  | CADTBound of string * ty
  | CTNatBound of ty
  | CField of ty * string * ty
type constraint_site = { cs_span : Ast.span; cs_name : string; }
type scheme = Mono of ty | Poly of int list * constraint_ list * ty
val _counter : int ref
val fresh_var : int -> ty
val repr : ty -> ty
val reset_tvar_display_names : unit -> unit
val _record_names : (string, Typecheck_types.record_name option) Hashtbl.t
val recover_record_name : (string * ty) list -> string option
val record_names_dump : unit -> (string * Typecheck_types.record_name option) list
val record_names_load : (string * Typecheck_types.record_name option) list -> unit
val pp_ty : ?parens:bool -> ty -> string
val pp_ty_pretty : ?indent:int -> ?width:int -> ty -> string
val pp_session_ty : session_ty -> string
type message_part =
    MPText of string
  | MPCode of string
  | MPType of ty
  | MPBreak
  | MPBullet of message_part list
type lin_entry = {
  le_name : string;
  le_lin : Ast.linearity;
  le_used : bool ref;
  le_first_use : Ast.span option ref;
  le_pending : ty option;
  le_dup : Ast.span option ref;
  le_mixed : Ast.span option ref;
  le_where : (Ast.span * string) list ref;
  le_exit : Err.label list ref;
  le_poisoned : bool ref;
}
type ctor_info = {
  ci_type : string;
  ci_params : string list;
  ci_arg_tys : Ast.ty list;
  ci_vis : Ast.visibility;
  ci_module : string;
  ci_is_actor_msg : bool;
  ci_reply : Ast.ty option;
}
type import_entry = {
  ie_span : Ast.span;
  ie_desc : string;
  ie_matches : string -> bool;
  ie_used : bool ref;
  ie_used_names : (string, unit) Hashtbl.t;
}
type import_index = {
  ie_exact_index : (string, import_entry list) Hashtbl.t;
  ie_prefix_index : (string, import_entry list) Hashtbl.t;
}
val make_import_index : unit -> import_index
val copy_import_index : import_index -> import_index
val import_index_add_exact : import_index -> string -> import_entry -> unit
type proto_info = {
  pi_def : Ast.protocol_def;
  pi_projections : (string * session_ty) list;
  pi_span : Ast.span;
  pi_positions : (string * (session_ty * March_ast.Protocol_states.pos) list) list;
}
module StrMap :
  sig
    type key = String.t
    type 'a t = 'a Map.Make(String).t
    val empty : 'a t
    val add : key -> 'a -> 'a t -> 'a t
    val add_to_list : key -> 'a -> 'a list t -> 'a list t
    val update : key -> ('a option -> 'a option) -> 'a t -> 'a t
    val singleton : key -> 'a -> 'a t
    val remove : key -> 'a t -> 'a t
    val merge :
      (key -> 'a option -> 'b option -> 'c option) -> 'a t -> 'b t -> 'c t
    val union : (key -> 'a -> 'a -> 'a option) -> 'a t -> 'a t -> 'a t
    val cardinal : 'a t -> int
    val bindings : 'a t -> (key * 'a) list
    val min_binding : 'a t -> key * 'a
    val min_binding_opt : 'a t -> (key * 'a) option
    val max_binding : 'a t -> key * 'a
    val max_binding_opt : 'a t -> (key * 'a) option
    val choose : 'a t -> key * 'a
    val choose_opt : 'a t -> (key * 'a) option
    val find : key -> 'a t -> 'a
    val find_opt : key -> 'a t -> 'a option
    val find_first : (key -> bool) -> 'a t -> key * 'a
    val find_first_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val find_last : (key -> bool) -> 'a t -> key * 'a
    val find_last_opt : (key -> bool) -> 'a t -> (key * 'a) option
    val iter : (key -> 'a -> unit) -> 'a t -> unit
    val fold : (key -> 'a -> 'acc -> 'acc) -> 'a t -> 'acc -> 'acc
    val map : ('a -> 'b) -> 'a t -> 'b t
    val mapi : (key -> 'a -> 'b) -> 'a t -> 'b t
    val filter : (key -> 'a -> bool) -> 'a t -> 'a t
    val filter_map : (key -> 'a -> 'b option) -> 'a t -> 'b t
    val partition : (key -> 'a -> bool) -> 'a t -> 'a t * 'a t
    val split : key -> 'a t -> 'a t * 'a option * 'a t
    val is_empty : 'a t -> bool
    val mem : key -> 'a t -> bool
    val equal : ('a -> 'a -> bool) -> 'a t -> 'a t -> bool
    val compare : ('a -> 'a -> int) -> 'a t -> 'a t -> int
    val for_all : (key -> 'a -> bool) -> 'a t -> bool
    val exists : (key -> 'a -> bool) -> 'a t -> bool
    val to_list : 'a t -> (key * 'a) list
    val of_list : (key * 'a) list -> 'a t
    val to_seq : 'a t -> (key * 'a) Seq.t
    val to_rev_seq : 'a t -> (key * 'a) Seq.t
    val to_seq_from : key -> 'a t -> (key * 'a) Seq.t
    val add_seq : (key * 'a) Seq.t -> 'a t -> 'a t
    val of_seq : (key * 'a) Seq.t -> 'a t
  end
type ref_record = {
  callee : string;
  caller : string;
  ref_kind : [ `Call | `Ctor | `TypeRef ];
  ref_file : string;
  ref_line : int;
}
type bound_origin =
  | Fn_decl
  | Iface_method of { iface : string; impl_ty : string option }
  | Impl_method of { iface : string; impl_ty : string }
  | Restrict_block of string
  | Dep_grant of { pkg : string; manifest : string; text : string }
type ref_use = Ref_call | Ref_value | Ref_spawn
type restrict_owner = {
  ro_owner : string;
  ro_ops : (string * string * Ast.span) list;
  ro_refs : (string * Ast.span * ref_use) list;
}
type grant_owner = {
  go_pkg : string;
  mutable go_refs : (string * Ast.span * string * ref_use) list;
  mutable go_ops : (string * Ast.span) list;
}
type fn_bound = { fb_caps : string list; fb_span : Ast.span; fb_site : Ast.span; fb_origin : bound_origin }
type env = {
  in_symbolic_predicate : bool;
  in_logical_predicate : bool;
  in_proof_hints : bool;
  vars : scheme StrMap.t;
  types : int StrMap.t;
  ctors : ctor_info list StrMap.t;
  records : (string list * (string * Ast.ty) list) StrMap.t;
  ty_aliases : (string list * Ast.ty) StrMap.t;
  level : int;
  lin : lin_entry list;
  errors : Err.ctx;
  pending_constraints : (constraint_ * constraint_site option) list ref;
  pending_fields : Typecheck_env.field_need list ref;
  decl_sites : (string, Ast.span) Hashtbl.t;
  type_map : (Ast.span, ty) Hashtbl.t;
  vault_calls : (Ast.span, (string * March_ast.Vault_dispatch.operation)) Hashtbl.t;
  json_derive_sites : (string * Ast.span) list;
  record_names_snapshot : (string * Typecheck_types.record_name option) list;
  refs : ref_record list ref;
  current_decl : string ref;
  scheme_witnesses : (int list, constraint_ list * ty) Hashtbl.t;
  inst_witnesses : (Ast.span, int list * ty list) Hashtbl.t;
  interfaces : Ast.interface_def StrMap.t;
  sigs : (string * Ast.sig_def) list;
  mod_needs : string list;
  mod_need_scopes : (string * string option) list;
  need_scope_stack : (string * string option) list list;
  module_need_scopes : (string * (string * string option) list) list;
  module_caps : (string * string list) list;
  protocols : proto_info StrMap.t;
  impls : (ty * Ast.span * string option * (string * ty) list) list StrMap.t;
  import_tracker : import_entry list ref;
  import_idx : import_index;
  deferred_check4 : (string * string list * string * Ast.span) list ref;
  deferred_unused_needs : (string * string * Ast.span) list ref;
  local_fns : unit StrMap.t;
  fn_arities : (int * Ast.span) StrMap.t;
  qual_fn_arities : (int * Ast.span) StrMap.t;
  param_call_arities : (Ast.span * (string * int option) list) StrMap.t;
  qual_fn_names : unit StrMap.t;
  binder_spans : Ast.span StrMap.t;
  pat_spans : (string, Ast.span) Hashtbl.t;
  lambda_arities : (int * Ast.span * Ast.span option) StrMap.t;
  fn_aliases : (int * string) StrMap.t;
  plain_let_names : StringSet.t;
  proof_caps : (string * string) list;
  always_linear_types : string list;
  current_module : string;
  gated_shadowed : StringSet.t;
  (** [Typecheck_builtins.stdlib_only] names rebound by a non-builtin binding
      in this scope; a reference to one resolves to that binding, so the
      stdlib-only gate lets it through. See the implementation's comment. *)
  cur_fn_public : bool;
  cap_qual_prefix : string;
  own_records : string list;
  enclosing_package : string;
  no_panic_mod : bool;
  no_panic_modules : string list;
  nonexhaustive_match_spans : Ast.span list ref;
  trusted_linear_body : bool;
  linear_ok_ids : (int, unit) Hashtbl.t;
  linear_generic_uses : (Ast.span, string * int list * ty list * ty * bool) Hashtbl.t;
  actor_init_sigs : (string, (string * ty) list) Hashtbl.t;
  actor_names : (string, unit) Hashtbl.t;
  cap_dicts : (string * string) list;
  cap_dict_decl_sites : (Ast.span * string * string) list ref;
  cap_impl_sites : (Ast.span * ty * ty * bool * string) list ref;
  cap_dict_sites : Ast.span list ref;
  mint_cap_sites : (Ast.span * ty * bool * string) list ref;
  node_send_sites : (Ast.span * string * ty) list ref;
  json_codecs : ty list ref;
  json_cap_sites : (Ast.span * ty * string) list ref;
  pure_mod : bool;
  no_extern_mod : bool;
  deterministic_mod : bool;
  cap_closures : (string, string list) Hashtbl.t;
  own_cap_closures : (string, string list) Hashtbl.t;
  body_cap_closures : (string, string list) Hashtbl.t;
  stdlib_fns : (string, unit) Hashtbl.t;
  net_dest_params : (string, int) Hashtbl.t;
  deprecated_fns : (scheme * Ast.span * string) list ref;
  stdlib_internal_actors : (string, string) Hashtbl.t;
  stdlib_internal_fns : (string, string * scheme * string option) Hashtbl.t;
  ceiling_extra_roots : (string, unit) Hashtbl.t;
  fn_scopes : (string, string) Hashtbl.t;
  fn_refs : (string, string list) Hashtbl.t;
  fn_row_bodies : (string, (string list * Ast.expr) list) Hashtbl.t;
  role_grants : (string * string, string list * Ast.span) Hashtbl.t;
  fn_grant_points : (string, string list * Ast.span) Hashtbl.t;
  scoped_params : (string, int list) Hashtbl.t;
  fn_bound_points : (string, fn_bound) Hashtbl.t;
  restrict_owners : (string, restrict_owner) Hashtbl.t;
  grant_owners : (string, grant_owner) Hashtbl.t;
  grant_module_pkgs : (string, string) Hashtbl.t;
  module_scopes : (string, string list * (string * string) list) Hashtbl.t;
  edge_module_roots : (string, string) Hashtbl.t;
  local_mods : string list StrMap.t;
  offer_conts : (session_ty ref * (string * session_ty) list) list ref;
  offer_labels :
    (string * (session_ty ref * (string * session_ty) list)) list;
}
val make_env : Err.ctx -> (Ast.span, ty) Hashtbl.t -> env
val lookup_ctor : StrMap.key -> env -> ctor_info option
val add_ctor :
  string -> ctor_info -> ctor_info list StrMap.t -> ctor_info list StrMap.t
val instantiate : ?use_span:Ast.span -> ?use_name:string -> int -> env -> scheme -> ty
val stdlib_source_files : string list ref
val cap_strict_ceiling : bool ref

(** [--dump-role-authority]: print the effective-authority report for every
    role with a `role R needs ...` grant (the callbacks passed to the runner
    fronts, what they reach, the functions they reference as values and the
    actors behind them, each with its capabilities).  A report, not a check;
    set by the driver. *)
val dump_role_authority : bool ref

(** `main`'s launch request (ocap phase 4, decision 3) as the program entry
    hands it to [Authority.launch_init]: the canonical text (`main`'s `Cap`
    parameter kinds, then its `needs` entries, each printed as written,
    joined by [", "]; with neither, the module's `needs` line) and whether
    any entry carries a scope.  A module with no `main` asks for its
    `needs` line.  A test file does not use this: its request is
    [March_ast.Cap_request.test_request], its `needs` line whatever `main`
    it declares. *)
val launch_request : Ast.module_ -> string * bool

(** Per-role FULL capability closures for the hot-deploy manifest's
    [ROLE <Proto.Role> caps=...] lines (distributed-deploys build step 10):
    [(proto.role, normalized sorted IO caps, per-cap reach chain)], one entry
    per role with a grant, from the same [Cap_rows.solve] over the role roots
    that [check_role_grants] runs.  Sorted by role. *)
val role_capability_closures :
  env -> (string * string list * (string * string list) list) list
val builtin_cap_table : (string * string) list
val locally_declared_names_of : Ast.decl list -> (string, unit) Hashtbl.t
val builtin_interface_bindings : (string * scheme) list
val prelude_collision_builtin_names : string list
val prelude_collision_iface_arities : (string * int) list
val base_env : Err.ctx -> (Ast.span, ty) Hashtbl.t -> env
val session_ty_equal : session_ty -> session_ty -> bool
val normalize_tnat : ty -> ty
val record_use : string -> March_ast.Ast.span -> env -> unit
val bind_vars_with_linearity : (string * scheme) list -> env -> env
val span_of_expr : Ast.expr -> Ast.span
type spat =
    SPWild
  | SPCon of string * spat list
  | SPLit of Ast.literal
  | SPTup of spat list
  | SPRec of (string * spat) list
val unfold_srec : session_ty -> session_ty
val infer_expr : env -> Ast.expr -> ty

(** [infer_expr], then check the interface constraints the expression
    left pending, reporting a missing impl into [env.errors]. Use it for a
    whole REPL input. *)
val infer_repl_expr : env -> Ast.expr -> ty
val fn_transitive_capability_closures_tbl :
  env -> (string, string list) Hashtbl.t
val check_module_needs :
  env -> Ast.name -> cap_qname_prefix:string -> Ast.decl list -> unit
val check_deferred_imports : env -> unit
val fn_capability_closures : env -> (string * string list) list
val declared_cap_scopes : env -> (string * string option) list
val declared_net_scopes :
  env -> entry_module:string -> (string * March_caps.Host_scope.decl list) list
val fn_own_capability_closures : env -> (string * string list) list

(** Caps a function reaches through the stdlib functions it references
    (`Socket.connect` charges [IO.NetConnect]), not counting its own body's
    builtins.  `march caps` unions this with [fn_own_capability_closures]. *)
val fn_stdlib_mediated_caps : env -> string -> string list

(** [march facts]: the program as sorted fact lines, the schema line first
    ({!Typecheck_facts}, which documents the relations).  [entry_module] names
    the module whose functions are keyed bare. *)
val program_facts :
  entry_module:string -> ?sites:(string * string * int) list -> ?modules:(string * string) list ->
  ?actors:(string * string * Ast.actor_def) list -> ?extra:string list list -> env -> string list
val fn_transitive_capability_closures : env -> (string * string list) list
val subst_svar : string -> session_ty -> session_ty -> session_ty
val dual_session_ty : session_ty -> session_ty
val panic_surface_contracted : StringSet.t
val proof_based_panic_surface : bool ref
val panic_surface_suggestion : string -> string
val check_no_panic_module : Err.ctx -> env -> Ast.decl list -> unit

(** Check one declaration as a check of its own (the REPL).  Every function it
    adds to the environment has its final type, so later checks can use it. *)
val check_decl : env -> Ast.decl -> env

(** Bind an interface declared in module [prefix] under its qualified and bare
    names, with its methods, as [check_module]'s pre-pass does (the REPL, which
    checks one declaration at a time, uses it for a loaded module). *)
val prebind_interface_decl : prefix:string -> Ast.interface_def -> env -> env

val register_impl_shape :
  ?decl_module:string -> ?own_types:string list -> env -> Ast.impl_def -> env
val render_cap_chain : string list -> string
val last_nonexhaustive_match_spans : Ast.span list ref

(** Everything a check leaves in the shared tables, lists and environment, as
    lines, with type variables by number.  For the verify mode of the module
    store (specs/features/typecheck-module-store.md). *)
val store_state_lines : env -> string list

(** The stdlib's type identities and the identities of type names written
    in stdlib files, as the last unseeded check left them; a seeded
    [check_module_core] uses them.  Set it when loading a cached stdlib env. *)
type stdlib_seed = {
  seed_ids : (string * int) list;
  seed_refs : (Ast.span * string) list;
}
val stdlib_seed : stdlib_seed ref

(* What a check reads of its seed before it needs the seed's whole
   environment; see the definition. *)
type seed_summary = {
  ss_variant_types : string list;
  ss_identities : (string * int) list;
  ss_record_names : (string * Typecheck_types.record_name option) list;
  ss_json_derive_sites : (string * Ast.span) list;
  ss_current_module : string;
  ss_enclosing_package : string;
  ss_own_records : string list;
}
val seed_summary_of : env -> seed_summary

(* [?seed]: the seed as its summary and a lazy environment, forced only
   when the check needs it (a check that takes the dependencies from a
   stored layer does not).  [?seed_env] is the same seed given eagerly.
   [?layer]: check the dependency modules ahead of the rest and store, or
   reuse, the state that check ends in ([Typecheck_layer],
   specs/features/typecheck-layer.md).  Only with a seed; without a usable
   layer the check is the whole-program one. *)
val check_module_core :
  ?errors:Err.ctx ->
  ?seed_env:env ->
  ?seed:seed_summary * env Lazy.t ->
  ?layer:Typecheck_layer.hooks ->
  Ast.module_ -> Err.ctx * (Ast.span, ty) Hashtbl.t * env
val test_build : bool ref

val forget_module : string -> env -> env
(** The env without a module's qualified names and exported constructors: a
    session (the REPL, the editor) where a user module takes a stdlib module's
    place. *)

(** Whether [decls] mention the module [name], or something in it. *)
val mentions_module : string -> March_ast.Ast.decl list -> bool

(** The references from a program's library modules to the program itself, its
    entry module: [check_module_core] refuses them ([Typecheck_entry]).  The
    REPL asks before it loads a file.  [stdlib] has the builtins and the
    standard library in scope. *)
val entry_references : stdlib:env Lazy.t -> March_ast.Ast.module_ -> Typecheck_entry.reference list

val check_module :
  ?errors:Err.ctx -> Ast.module_ -> Err.ctx * (Ast.span, ty) Hashtbl.t
val check_module_with_refs :
  ?errors:Err.ctx ->
  Ast.module_ -> Err.ctx * (Ast.span, ty) Hashtbl.t * ref_record list
val check_module_with_env :
  env -> Ast.module_ -> Err.ctx * (Ast.span, ty) Hashtbl.t
val check_module_with_env_full :
  env -> Ast.module_ -> Err.ctx * (Ast.span, ty) Hashtbl.t * env
val check_module_full :
  ?errors:Err.ctx ->
  ?seed_env:env ->
  ?seed:seed_summary * env Lazy.t ->
  ?layer:Typecheck_layer.hooks ->
  Ast.module_ -> Err.ctx * (Ast.span, ty) Hashtbl.t * env
val check_letq_repl : env -> Ast.pattern -> Ast.expr -> env
val check_letstar_repl : env -> Ast.pattern -> Ast.expr -> env

(** Capture inference (ocap phase 8a): every function value's inferred
    capture set.  [decls] is the whole checked program (stdlib included).
    Adds no diagnostic.  See [Capture]. *)
val capture_analyse :
  ?unsound:[ `Drop_callee_effect | `Drop_arg_flow | `Narrow_values | `Escape ] ->
  ?all:bool -> ?migrate:bool -> env -> Ast.decl list -> Capture.result

(** Call the function on an expression and on every expression inside it. *)
val iter_expr : (March_ast.Ast.expr -> unit) -> March_ast.Ast.expr -> unit
