(** The type environment: what is in scope, and how it is entered and left.

    Interface for {!Typecheck_env}, added 2026-08-27 by the same pass that gave
    the four highest-churn compiler files one (see
    [specs/progress/2026-08-25-mli-interfaces-top-churn-files.md]).

    {2 This module is [include]d, so this interface is load-bearing at a
        distance}

    [Typecheck] does [include Typecheck_env], not [open], which means every
    name declared here becomes part of [Typecheck]'s own surface and is reached
    by consumers through [let open Typecheck] and through the [Tc.] / [TC.] /
    [T.] aliases that no grep can see.  Anything omitted here disappears from
    [Typecheck] too.  So the curation below is deliberately minimal: of the 42
    values the module exported before this file existed, 40 are still exported.
    Only [edit_distance] and [suggest_module_name] are hidden — both are used
    solely by the [suggest_*] helpers in this file, and nothing anywhere else
    refers to either.

    That near-zero reduction is the correct answer, not a lazy one.  This band
    was lifted verbatim out of [Typecheck] as a coherent unit on 2026-08-26, so
    unlike the older files it never had time to accumulate accidental surface.

    The record types are all left manifest.  [env] in particular is threaded
    through the entire checker by field access; making it abstract would be a
    rewrite, not an interface.

    The mutable cells declared in the implementation stay single physical
    cells: [include] aliases them rather than copying them, and declaring them
    here does not change that. *)

type lin_entry = {
  le_name : string;
  le_lin : Typecheck_types.Ast.linearity;
  le_used : bool ref;
  le_first_use : Typecheck_types.Ast.span option ref;
  le_pending : Typecheck_types.ty option;
  le_dup : Typecheck_types.Ast.span option ref;
  le_mixed : Typecheck_types.Ast.span option ref;
  le_where : (Typecheck_types.Ast.span * string) list ref;
  le_exit : Typecheck_types.Err.label list ref;
  le_poisoned : bool ref;
}
type ctor_info = {
  ci_type : string;
  ci_params : string list;
  ci_arg_tys : Typecheck_types.Ast.ty list;
  ci_vis : Typecheck_types.Ast.visibility;
  ci_module : string;
  ci_is_actor_msg : bool;
  ci_reply : Typecheck_types.Ast.ty option;
}
type import_entry = {
  ie_span : Typecheck_types.Ast.span;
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
val import_index_add_exact : import_index -> string -> import_entry -> unit
val import_index_add_prefix : import_index -> string -> import_entry -> unit
type proto_info = {
  pi_def : Typecheck_types.Ast.protocol_def;
  pi_projections : (string * Typecheck_types.session_ty) list;
  pi_span : Typecheck_types.Ast.span;
  pi_positions : (string * (Typecheck_types.session_ty * March_ast.Protocol_states.pos) list) list;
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
val qualify_ref_name : string -> string -> string
type bound_origin =
  | Fn_decl
  | Iface_method of { iface : string; impl_ty : string option }
  | Impl_method of { iface : string; impl_ty : string }
  | Restrict_block of string
  | Dep_grant of { pkg : string; manifest : string; text : string }
type ref_use = Ref_call | Ref_value | Ref_spawn
type restrict_owner = {
  ro_owner : string;
  ro_ops : (string * string * Typecheck_types.Ast.span) list;
  ro_refs : (string * Typecheck_types.Ast.span * ref_use) list;
}
type grant_owner = {
  go_pkg : string;
  mutable go_refs : (string * Typecheck_types.Ast.span * string * ref_use) list;
  mutable go_ops : (string * Typecheck_types.Ast.span) list;
}
type fn_bound = {
  fb_caps : string list;
  fb_span : Typecheck_types.Ast.span;
  fb_site : Typecheck_types.Ast.span;
  fb_origin : bound_origin;
}


(** The type synthesised for an actor's messages ([actor ^ "_Msg"]). *)
val actor_msg_type_name : string -> string
val actor_msg_ctor_keys : ci_module:string -> string -> string -> string list

(** [Some "<Actor>_Msg"] when the name is spelled `<Actor>.Msg` (scope not checked). *)
val actor_msg_alias_target : string -> string option

(** One [CField] constraint waiting for the record's type to be known. *)
type field_need = {
  need_rec : Typecheck_types.ty;
  need_name : string;
  need_ty : Typecheck_types.ty;
  need_site : Typecheck_types.constraint_site option;
  need_read : bool;
}

type env = {
  in_symbolic_predicate : bool;
  in_logical_predicate : bool;
  in_proof_hints : bool;
  vars : Typecheck_types.scheme StrMap.t;
  types : int StrMap.t;
  ctors : ctor_info list StrMap.t;
  records :
    (string list * (string * Typecheck_types.Ast.ty) list)
    StrMap.t;
  ty_aliases : (string list * Typecheck_types.Ast.ty) StrMap.t;
  level : int;
  lin : lin_entry list;
  errors : Typecheck_types.Err.ctx;
  pending_constraints :
    (Typecheck_types.constraint_ * Typecheck_types.constraint_site option) list ref;
  pending_fields : field_need list ref;
  decl_sites : (string, Typecheck_types.Ast.span) Hashtbl.t;
  type_map :
    (Typecheck_types.Ast.span,
     Typecheck_types.ty)
    Hashtbl.t;
  vault_calls : (Typecheck_types.Ast.span, (string * March_ast.Vault_dispatch.operation)) Hashtbl.t;
  json_derive_sites : (string * Typecheck_types.Ast.span) list;
  record_names_snapshot : (string * Typecheck_types.record_name option) list;
  refs : ref_record list ref;
  current_decl : string ref;
  scheme_witnesses :
    (int list,
     Typecheck_types.constraint_ list *
     Typecheck_types.ty)
    Hashtbl.t;
  inst_witnesses :
    (Typecheck_types.Ast.span,
     int list * Typecheck_types.ty list)
    Hashtbl.t;
  interfaces : Typecheck_types.Ast.interface_def StrMap.t;
  sigs : (string * Typecheck_types.Ast.sig_def) list;
  mod_needs : string list;
  mod_need_scopes : (string * string option) list;
  need_scope_stack : (string * string option) list list;
  module_need_scopes : (string * (string * string option) list) list;
  module_caps : (string * string list) list;
  protocols : proto_info StrMap.t;
  impls :
    (Typecheck_types.ty *
     Typecheck_types.Ast.span * string option * (string * Typecheck_types.ty) list)
    list StrMap.t;
  import_tracker : import_entry list ref;
  import_idx : import_index;
  deferred_check4 : (string * string list * string * Typecheck_types.Ast.span * string list) list ref;
  deferred_unused_needs : (string * string * Typecheck_types.Ast.span) list ref;
  local_fns : unit StrMap.t;
  fn_arities : (int * Typecheck_types.Ast.span) StrMap.t;
  qual_fn_arities : (int * Typecheck_types.Ast.span) StrMap.t;
  param_call_arities : (Typecheck_types.Ast.span * (string * int option) list) StrMap.t;
  qual_fn_names : unit StrMap.t;
  binder_spans : Typecheck_types.Ast.span StrMap.t;
  pat_spans : (string, Typecheck_types.Ast.span) Hashtbl.t;
  lambda_arities : (int * Typecheck_types.Ast.span * Typecheck_types.Ast.span option) StrMap.t;
  fn_aliases : (int * string) StrMap.t;
  plain_let_names : Typecheck_types.StringSet.t;
  proof_caps : (string * string) list;
  always_linear_types : string list;
  current_module : string;
  gated_shadowed : Typecheck_types.StringSet.t;
  (** [Typecheck_builtins.stdlib_only] names rebound by a non-builtin binding
      in this scope; a reference to one resolves to that binding, so the
      stdlib-only gate lets it through. See the implementation's comment. *)
  cur_fn_public : bool;
  cap_qual_prefix : string;
  own_records : string list;
  (** Record types whose bare name means the record in the module being
      checked: its own and its enclosing modules' ([own_records_in]). *)
  enclosing_package : string;
  no_panic_mod : bool;
  no_panic_modules : string list;
  nonexhaustive_match_spans :
    Typecheck_types.Ast.span list ref;
  trusted_linear_body : bool;
  linear_ok_ids : (int, unit) Hashtbl.t;
  linear_generic_uses :
    (Typecheck_types.Ast.span,
     string * int list * Typecheck_types.ty list * Typecheck_types.ty * bool) Hashtbl.t;
  actor_init_sigs : (string, (string * Typecheck_types.ty) list) Hashtbl.t;
  (** Actor name -> its `init(p : T, …)` parameters (D24); [] for the bare
      form.  Shared hashtable, written by [DActor], read at `spawn` sites. *)
  actor_names : (string, unit) Hashtbl.t;
  (** Every declared actor's name, bare and module-qualified. *)
  cap_dicts : (string * string) list;
  cap_dict_decl_sites :
    (Typecheck_types.Ast.span * string * string) list ref;
  cap_impl_sites :
    (Typecheck_types.Ast.span *
     Typecheck_types.ty * Typecheck_types.ty * bool * string)
    list ref;
  cap_dict_sites : Typecheck_types.Ast.span list ref;
  mint_cap_sites :
    (Typecheck_types.Ast.span *
     Typecheck_types.ty * bool * string)
    list ref;
  node_send_sites : (Typecheck_types.Ast.span * string * Typecheck_types.ty) list ref;
  json_codecs : Typecheck_types.ty list ref;
  (** Every `Node.send` / `Node.enqueue` site (span, callee, instantiated arrow); see the .ml. *)
  json_cap_sites :
    (Typecheck_types.Ast.span *
     Typecheck_types.ty * string)
    list ref;
  pure_mod : bool;
  no_extern_mod : bool;
  deterministic_mod : bool;
  cap_closures : (string, string list) Hashtbl.t;
  own_cap_closures : (string, string list) Hashtbl.t;
  body_cap_closures : (string, string list) Hashtbl.t;
  stdlib_fns : (string, unit) Hashtbl.t;
  net_dest_params : (string, int) Hashtbl.t;
  deprecated_fns : (Typecheck_types.scheme * Typecheck_types.Ast.span * string) list ref;
  (** [@[deprecated("message")]] functions: exported scheme, declaring
      module's span, message.  See the implementation's comment. *)
  stdlib_internal_actors : (string, string) Hashtbl.t;
  (** See typecheck_env.ml. *)
  stdlib_internal_fns : (string, string * Typecheck_types.scheme * string option) Hashtbl.t;
  ceiling_extra_roots : (string, unit) Hashtbl.t;
  fn_scopes : (string, string) Hashtbl.t;
  fn_refs : (string, string list) Hashtbl.t;
  fn_row_bodies :
    (string, (string list * Typecheck_types.Ast.expr) list)
    Hashtbl.t;
  role_grants :
    (string * string, string list * Typecheck_types.Ast.span)
    Hashtbl.t;
  fn_grant_points :
    (string, string list * Typecheck_types.Ast.span)
    Hashtbl.t;
  scoped_params : (string, int list) Hashtbl.t;
  (** Functions with a `scoped` callback parameter (ocap phase 8b): qualified
      name (as [fn_refs]) to the 0-based indices of those parameters. *)
  fn_bound_points : (string, fn_bound) Hashtbl.t;
  restrict_owners : (string, restrict_owner) Hashtbl.t;
  grant_owners : (string, grant_owner) Hashtbl.t;
  grant_module_pkgs : (string, string) Hashtbl.t;
  module_scopes : (string, string list * (string * string) list) Hashtbl.t;
  (** Every module's imported module paths and aliases, by capability-key
      prefix; the rows resolve `import`/`alias` spellings with it. *)
  edge_module_roots : (string, string) Hashtbl.t;
  (** Under nested grants: each module (capability-key prefix) to the
      library root of the package its file lies in
      ([Dep_grants.owner_of_file]).  Empty without nested grants. *)
  entry_file : string;
  (** The entry module's source file, [""] when it has none: what tells the
      entry's own nested modules from the modules loaded beside it. *)
  entry_fns : (string * Typecheck_types.scheme option * (int * Typecheck_types.Ast.span) option) list;
  (** The entry module's top-level functions, each with what its bare name
      meant before pass 1 bound it.  A module from another file is checked
      with those meanings ([Typecheck.without_entry_fns]): the entry's `f` is
      `App.f` there, as any other module's is. *)
  local_mods : string list StrMap.t;
  offer_conts :
    (Typecheck_types.session_ty ref *
     (string * Typecheck_types.session_ty) list)
    list ref;
  offer_labels :
    (string *
     (Typecheck_types.session_ty ref *
      (string * Typecheck_types.session_ty) list))
    list;
}
val make_env :
  Typecheck_types.Err.ctx ->
  (Typecheck_types.Ast.span,
   Typecheck_types.ty)
  Hashtbl.t -> env

(** Generation of the tables the capability-closure solve reads
    ([fn_scopes], [module_scopes], [own_cap_closures], [fn_refs]); bumped by
    every write to them.  Write those tables only through [cap_tbl_replace]
    and [cap_tbl_remove], or [Typecheck_caps]'s closure memo goes stale. *)
val cap_solve_generation : int ref
val cap_tbl_replace : ('k, 'v) Hashtbl.t -> 'k -> 'v -> unit
val cap_tbl_remove : ('k, 'v) Hashtbl.t -> 'k -> unit

val enter_level : env -> env
val leave_level : env -> env
val with_no_caller : env -> (unit -> 'a) -> 'a
val session_pending : Typecheck_types.session_ty -> bool
val offer_catchall_depth : int ref
val offer_unrefined_message : string -> string
val demote_to_monomorphic : Typecheck_types.ty -> unit
val demote_to_level : int -> Typecheck_types.ty -> unit
val demote_vault_handle_vars : Typecheck_types.ty -> unit
val demote_block_vault_handle_vars : Typecheck_types.ty -> unit
val with_vault_pin_frame :
  int -> ((Typecheck_types.ty list -> unit) -> 'a) -> 'a
val test_build : bool ref

val lookup_var :
  StrMap.key -> env -> Typecheck_types.scheme option
val lookup_type : StrMap.key -> env -> int option

(** [types] with a type declaration registered at its arity, under its bare
    name and its nominal identity; a user variant named like a base type is
    registered under its identity only, so the bare name stays the base
    type's. *)

val add_decl_type : March_ast.Ast.name -> int -> int StrMap.t -> int StrMap.t
(* Keys of [Typecheck_builtins.builtin_types], installed when that module
   loads; [canon_type_name] never rewrites one. *)
val builtin_type_keys : (string, unit) Hashtbl.t
val canon_type_name : env -> string -> int -> string
val canon_qualified_tcons : env -> Typecheck_types.ty -> Typecheck_types.ty
(* [canon_qualified_tcons] for a builtin signature at a use site, after
   loading the module of any qualified type whose bare name is not in scope. *)
val canon_builtin_sig : env -> Typecheck_types.ty -> Typecheck_types.ty
val cap_bare_name : string -> string
val resolve_cap_dict_type : env -> string -> string option
val resolves_always_linear : string -> env -> bool
val always_affine_key : string -> string
val resolves_always_affine : string -> env -> bool
val lookup_ctor : StrMap.key -> env -> ctor_info option
val lookup_ctor_same_module : string -> env -> ctor_info option
val lookup_ctor_in_type : StrMap.key -> string -> env -> ctor_info option
val lookup_ctor_in_type_unique :
  StrMap.key -> string -> env -> ctor_info option
val add_ctor :
  string -> ctor_info -> ctor_info list StrMap.t -> ctor_info list StrMap.t

(** Bare-keyed constructors whose parent type is exactly the given name
    (first info of that type per key, descending key order).  Indexed per
    [ctors] map value once that value has been queried a few times. *)
val bare_ctors_of_type :
  ctor_info list StrMap.t -> string -> (string * ctor_info) list

(** [own_records] for a module body nested in a module whose value is
    [outer]. *)
val own_records_in :
  outer:string list -> Typecheck_types.Ast.decl list -> string list

(** True when some constructor's parent type is the name or ends in
    ["." ^ name].  Same index as [bare_ctors_of_type]. *)
val ctors_name_a_variant : ctor_info list StrMap.t -> string -> bool
val program_private_ctors : (string, string * string) Hashtbl.t
val note_program_members :
  entry:string -> entry_file:string -> Typecheck_types.Ast.decl list -> unit
val forget_program_members : unit -> unit
val is_program_module : string -> bool
val program_module_lacks : string -> env -> bool
val program_let_of : string -> (string * string) option
val imported_let : Typecheck_types.Ast.name -> env -> string option
val note_private_ctors : ?path:string -> March_ast.Ast.decl list -> unit
(** Record the private constructors of the modules in a program about to be
    checked, for {!private_ctor_msg}. *)

val private_ctor_msg : use:[ `Build | `Match ] -> string -> env -> string option
(** The [private_constructor] error for a constructor that did not resolve,
    when it is one: its module, and the public functions to use instead. *)

val forget_module : string -> env -> env
(** The env without a module's qualified names and exported constructors, for
    a session where a user module takes a stdlib module's place. *)

val split_qualified : string -> (string * string) option

(** The declared scheme of a function read from the registry, built from its
    annotations; [None] when they do not give one.  Set by [Typecheck]. *)
val registry_fn_scheme :
  (March_ast.Ast.fn_def -> Typecheck_types.scheme option) ref

val load_module_into_env :
  string -> March_modules.Module_registry.module_exports -> env -> env
val resolve_qualified_var :
  string -> env -> env * Typecheck_types.scheme option
val resolve_qualified_type : string -> env -> env * int option
val resolve_qualified_ctor : string -> env -> env * ctor_info option
val is_confirmed_private_qualified : string -> env -> bool
val qualified_error_msg : string -> env -> string
val qualified_fix : string -> env -> string option
val all_ctors_named : string -> env -> string list
val all_ctor_candidates_named : string -> env -> (string * string) list

(* Did-you-mean ranking (diagnostics-depth plan X8, tier 1): spelling
   candidates ranked by a read-only structural fit to what the position
   needs, then locality, then edit distance. See the implementation. *)
type suggest_need =
  | NeedType of Typecheck_types.ty
  | NeedSendTo of Typecheck_types.ty
val spelling_max_dist : int -> int

(** [Some "A"] for an actor's generated message type [A_Msg]. *)
val actor_of_msg_type : string -> string option
val is_generated_name : ?ctor_type:string -> string -> bool
val could_fit : Typecheck_types.ty -> Typecheck_types.ty -> bool
val scheme_body : Typecheck_types.scheme -> Typecheck_types.ty

val module_locality : env -> string -> int
(** 0: the current module; 1: other user code and the prelude; 2: a stdlib module. *)

val suggest_var_in_scope : ?need:Typecheck_types.ty -> string -> env -> string option
val suggest_field :
  ?need:Typecheck_types.ty -> string -> (string * Typecheck_types.ty) list -> string option
val suggest_ctors : ?need:suggest_need -> string -> env -> (string * string) list
val unknown_ctor_hint : ?need:suggest_need -> string -> env -> string
val unknown_ctor_fix : ?need:suggest_need -> string -> env -> string option
val field_guess_tier : string -> (string * 'a) list -> string -> March_errors.Errors.applicability
(* The stdlib-only builtin table; see [Typecheck_builtins.stdlib_only]. *)
val stdlib_only : (string * string) list ref

(* Add [name] to a [gated_shadowed] set when it is a stdlib-only builtin's. *)
val note_gated_rebind : string -> Typecheck_types.StringSet.t -> Typecheck_types.StringSet.t

val bind_var :
  ?span:Typecheck_types.Ast.span -> StrMap.key -> Typecheck_types.scheme -> env -> env
val bind_vars :
  (StrMap.key * Typecheck_types.scheme) list -> env -> env
val bind_linear :
  ?span:Typecheck_types.Ast.span ->
  StrMap.key ->
  Typecheck_types.Ast.linearity ->
  Typecheck_types.ty -> env -> env
val bind_pending : ?span:Typecheck_types.Ast.span -> StrMap.key -> Typecheck_types.ty -> env -> env
val generalize :
  int ->
  Typecheck_types.ty ->
  Typecheck_types.scheme
val inferred_scheme_ifaces : string list
val unknown_record_var :
  Typecheck_types.ty -> Typecheck_types.tvar ref option
val unknown_record_fields :
  env -> Typecheck_types.ty -> (string * Typecheck_types.ty) list
val lift_pending_constraints :
  env -> int -> Typecheck_types.scheme -> Typecheck_types.scheme
val instantiate :
  ?use_span:Typecheck_types.Ast.span ->
  ?use_name:string ->
  int ->
  env ->
  Typecheck_types.scheme ->
  Typecheck_types.ty

(** [instantiate] for a scheme known to be final; raises the scheme's
    constraints after the first [skip]. *)
val instantiate_known :
  ?use_span:Typecheck_types.Ast.span ->
  ?use_name:string ->
  ?skip:int ->
  int ->
  env ->
  Typecheck_types.scheme ->
  Typecheck_types.ty
val subst_vars :
  (int * Typecheck_types.ty) list -> Typecheck_types.ty -> Typecheck_types.ty

(* Early uses: see the .ml. *)

(** The level of a variable that stands for a part of a function's type that
    is not known yet.  Above 0, so the function that used it can still be
    generalized over it once it is settled; below the level of every body, so
    nothing generalizes over it before. *)
val open_level : int

type early_state =
  | Unchecked              (** the definition has not been reached *)
  | Checking of Typecheck_types.ty         (** its body is being checked; the type recursion sees *)
  | Open of Typecheck_types.scheme         (** checked, but its type rests on uses not settled yet:
                               the variables at [open_level] are still to be found *)
  | Closed of Typecheck_types.scheme       (** final *)

(** What an annotation says about a function before its body is checked. *)
type early_shape =
  | Declared of Typecheck_types.scheme     (** every parameter and the result are annotated *)
  | Partly of Typecheck_types.scheme       (** the arity and the annotated parts; the rest is unknown *)

type early_fn = {
  ef_name   : string;
  ef_module : string;            (** the path it is defined under *)
  ef_def    : Typecheck_types.Ast.fn_def option; (** [None] for a module-level [let] *)
  ef_span   : Typecheck_types.Ast.span;
  ef_ph     : Typecheck_types.ty;                (** the variable it is pre-bound to *)
  mutable ef_prebound : Typecheck_types.scheme option;  (** the scheme pass 1 read off its annotations,
                                        for other modules ([prebind_fn_scheme]) *)
  mutable ef_state    : early_state;
  mutable ef_uses     : early_use list;   (** early uses OF it *)
  mutable ef_deps     : early_use list;   (** early uses its own body made *)
  mutable ef_on_close : (unit -> unit) option;
}

and early_use = {
  eu_span   : Typecheck_types.Ast.span option;
  eu_name   : string;
  eu_ty     : Typecheck_types.ty;
  eu_env    : env;
  eu_target : early_fn;
  eu_owner  : early_fn option;   (** the function or [let] whose body it is in *)
  mutable eu_skip : int;         (** how many of the target's constraints it has raised *)
  mutable eu_args : Typecheck_types.Ast.span list; (** the arguments, when it is a call *)
  mutable eu_done : bool;
}

type early_table = {
  et_by_id  : (int, early_fn) Hashtbl.t;
  et_by_key : (string * Typecheck_types.Ast.span, early_fn) Hashtbl.t;
  mutable et_owner      : early_fn option;
  mutable et_open       : early_fn list;
  mutable et_unsettled  : int;
  mutable et_last       : early_use option;
  mutable et_covered    :
    (string * Typecheck_types.scheme * (int * Typecheck_types.Ast.span) option) list;
                           (** what the entry module's own functions cover *)
  mutable et_later      : (Typecheck_types.ty * (unit -> unit)) list;
                           (** judgements that wait for a type an early use gives *)
}

val new_early_table : unit -> early_table
val early : early_table ref
val early_shape_of : (env -> early_fn -> early_shape) ref
val early_register_scheme : early_fn -> Typecheck_types.scheme -> unit
val early_fn :
  path:string -> name:string -> span:Typecheck_types.Ast.span ->
  Typecheck_types.Ast.fn_def option -> early_fn
val early_fn_of_scheme : Typecheck_types.scheme -> early_fn option
val early_resolve : Typecheck_types.scheme -> Typecheck_types.scheme
val open_vars : ?except:int list -> Typecheck_types.ty list -> int list
val constraint_types : Typecheck_types.constraint_ -> Typecheck_types.ty list
val scheme_open_vars : Typecheck_types.scheme -> int list
val note_early_args :
  callee:Typecheck_types.Ast.span -> Typecheck_types.Ast.span list -> unit
