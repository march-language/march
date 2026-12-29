(** The capability checker: what a module declares it [needs], and whether the
    code inside it stays within that grant.

    This module is [include]d into [Typecheck] at the position its band used to
    occupy, so everything below is re-exported there — but [typecheck.mli] is
    the wall that decides what actually leaves the library. Four of the
    fifteen values the band used to export ([cap_annots_in_expr],
    [path_arg_builtins], [literal_path_uses], [cap_in_solved_ty]) are reached
    from nowhere outside this file and are now private to it.

    [check_module_needs] is the entry point: given a module's [needs]
    declaration it walks the module's decls and reports every use that escapes
    the grant. The [check_*_sites] trio are narrower single-purpose passes over
    the same environment, and the [fn_*_capability_closures] accessors expose
    the per-function capability sets the walk computes — the LSP and the
    capability-audit tooling read those. *)

open Typecheck_types
open Typecheck_env

(** Validate the scopes of a `needs` list (a module's [DNeeds] or a
    function's [fn_needs]): each scope must suit its capability, and a path
    scope must be absolute.  [sp] is the fallback span. *)
val validate_cap_scopes :
  March_errors.Errors.ctx -> sp:Ast.span -> (Ast.name list * string option) list -> unit

val is_migrate_fn_name : string -> bool

(** How an impl's type is spelled in its capability key, [Iface$Ty.method]. *)
val impl_ty_key : Ast.ty -> string

(** The literal-target scans the module-scope checks run, shared with
    {!Scoped_literal_check} (ocap phase 6, Q3). *)

type name_use =
  | NameLit of string * string * string * Ast.span
      (** function, capability, literal name, span of the literal *)
  | NameComputed of string * string * Ast.expr * Ast.span
      (** function, capability, the name expression, its call's span *)
  | NameListing of string * string * Ast.span
  | NameFnValue of string * string * Ast.span
      (** a name-taking function used as a value: its calls are out of sight *)

(** Every name use in an expression, in reverse source order. *)
val name_uses : ?resolve:(string -> string) -> name_use list -> Ast.expr -> name_use list

(** Literal path arguments at capability-builtin and entry-point call sites,
    (builtin, path, span of the literal), in reverse source order. *)
val literal_path_uses :
  (string * string * Ast.span) list -> Ast.expr -> (string * string * Ast.span) list

(** The name scopes the [(capability, scope)] declarations narrow a
    capability to; [None] when none covers it or an unscoped one does. *)
val name_scopes_for :
  (string * string option) list -> string -> March_caps.Name_scope.t list option

val check_module_needs :
  env -> Ast.name -> cap_qname_prefix:string -> Ast.decl list -> unit

(** Resolve Check-4 imports queued because the importee was not yet analysed
    (mutually importing siblings); fail-closed on the importee's whole set.
    Call once after the whole module run. *)
val check_deferred_imports : env -> unit

(** Single-purpose capability passes, each run once per [check_module]. *)

val check_json_cap_sites : env -> unit

(** The typed remote send: every recorded `Node.send` site must have a
    `derive Json` codec for its message type; records the minted type tag in
    [March_ast.Json_dispatch].  Fails closed on an unresolved type. *)
val check_node_send_sites : entry:string -> env -> unit

(** Every expression a module's own declarations evaluate: function bodies
    and guards, top-level lets, actor init and handlers, impl and interface
    default methods, app hooks, tests and setup blocks.  Nested modules are
    not entered. *)
val module_own_exprs : March_ast.Ast.decl list -> March_ast.Ast.expr list

val check_cap_dict_decls : env -> unit
val check_cap_impl_sites : env -> unit
val check_mint_cap_sites : env -> unit

(** Per-function capability sets, as computed by the walk above. [own] is what
    a function's own body demands; the [transitive] pair adds everything its
    callees demand. The [_tbl] forms are the underlying hashtables. *)

val fn_capability_rows_tbl :
  ?with_rows:bool -> env -> (string, March_caps.Cap_rows.row) Hashtbl.t

val fn_transitive_capability_closures_tbl :
  env -> (string, string list) Hashtbl.t

(** A7: a snapshot of the closure solve's input tables that answers
    [Hashtbl.find_opt (fn_transitive_capability_closures_tbl env) key] for one
    key at a time, walking only what that key reaches. *)
type closure_view

val closure_view_of : env -> closure_view
val closure_find : closure_view -> string -> string list option
(* SCRATCH (experiment S1): start [into] with every value [from] has solved. *)
val closure_seed : from:closure_view -> into:closure_view -> unit

(** Views built, lookups answered, and lookups that fell back to the full
    solve, since start. *)
val closure_views : int ref
val closure_lookups : int ref
val closure_fallbacks : int ref

val fn_capability_closures : env -> (string * string list) list
val fn_own_capability_closures : env -> (string * string list) list
val fn_transitive_capability_closures : env -> (string * string list) list
val declared_cap_scopes : env -> (string * string option) list
val declared_net_scopes :
  env -> entry_module:string -> (string * March_caps.Host_scope.decl list) list
