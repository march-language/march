(** The built-in world: the type constants, the capability tables, and the
    base environment every March module starts from.

    [include]d into [Typecheck] and [open]ed by [Typecheck_caps], so what stays
    here is what one of those two actually reads (plus what [typecheck.mli]
    re-exports). Thirteen of the thirty-nine values the band used to export are
    private to this file: the type constructors nothing outside builds
    ([t_list], [t_option], [t_pid], [t_vault] and the four dead [_t_*]
    duplicates), the interface-table constructors ([mk_builtin_iface],
    [mk_iface_method_scheme], [builtin_interfaces], [builtin_impls]) which
    exist only to feed [builtin_interface_bindings], and the [builtin_types] /
    [builtin_ctors] tables which exist only to feed [base_env]. *)

open Typecheck_types
open Typecheck_env

(** {1 Type constants} *)

val t_int : ty
val t_float : ty
val t_bool : ty
val t_string : ty
val t_unit : ty
val t_atom : ty
val t_result : ty -> ty -> ty

(** {1 Stdlib provenance}

    [stdlib_source_files] is set before checking, by every stdlib loader
    through [note_stdlib_decls] (and by the driver directly); [span_is_stdlib]
    is the predicate the diagnostic filter reads off it. Mutating the ref after
    a check has started will not retroactively reclassify spans. *)

val stdlib_source_files : string list ref

(** The real paths of the directories the stdlib was loaded from. A file whose
    real path is under one of them is the stdlib's ([file_is_stdlib]), whatever
    spelling names it. Registered by every stdlib loader with
    [note_stdlib_root]; never inferred from a file's basename. *)
val stdlib_roots : string list ref
val note_stdlib_root : string -> unit

(** How [note_stdlib_root] and [file_is_stdlib] canonicalise a path. The
    loader installs [Unix.realpath] (wrapped in an option); the default
    answers [None], under which no root is ever registered. *)
val stdlib_realpath : (string -> string option) ref

(** The files a list of loaded stdlib declarations came from (every [DFn] and
    [DMod] span's file, recursively; the two no-file spellings excluded). *)
val stdlib_span_files : Ast.decl list -> string list

(** Add [stdlib_span_files decls] to [stdlib_source_files] (a union). Called by
    every loader of the stdlib on what it loaded, so no typechecking entry
    point can reject the stdlib's own calls to a [stdlib_only] builtin. *)
val note_stdlib_decls : Ast.decl list -> unit

(** The one "is this a stdlib file?" predicate: [span_is_stdlib] (and so the
    stdlib-only gates) and the driver's diagnostic filter all use it. *)
val file_is_stdlib : string -> bool

(** The program's entry file, set by the driver once its arguments are read;
    [file_is_dependency] compares against it. *)
val entry_file : string option ref

(** Whether [f] belongs to a dependency rather than the package being built:
    it is in a package the dependency grants name
    ([March_caps.Dep_grants.package_of_file]), or its nearest directory
    holding a [forge.toml] exists and is not the entry file's (forge gives
    every dependency its own root).  Otherwise (no [forge.toml] above it, or
    no entry file) it is the package's own.  In a
    dependency the written-signature rules of ocap phase 8c-2 are warnings
    for one release. *)
val file_is_dependency : string -> bool

(** The names of every built-in type of the base environment
    ([builtin_types]), for a consumer that must know which short type names
    the typechecker already gives a meaning to (the refinement checker counts
    each as a declarant of its name: a user type of the same short name is
    conflated with it). *)
val builtin_type_names : string list

(** True iff [s] is the bare name some built-in type is spelled with at a use:
    a user variant type of that name gets its own identity
    ([Typecheck_nominal.compute]). *)
val is_base_type_short_name : string -> bool

(** Every built-in type of the base environment with its arity (the number of
    type arguments it takes). The refinement checker counts a built-in as a
    declarant of its short name only at that arity: the typechecker does not
    unify a user type of another arity with it. *)
val builtin_types : (string * int) list
val span_is_stdlib : Ast.span -> bool

(** The control plane's generated-wiring file tag; equals
    [Hot_reload.control_wiring_file] (pinned by test_stdlib_only). *)
val control_wiring_file : string

(** ["<cap-dispatch>"]: the file of a test build's generated dispatch
    wrappers (ocap phase 7), which may name the stdlib-only mock registry. *)
val cap_dispatch_file : string

(** [span_is_stdlib], or the generated control wiring: who may name a
    [@[stdlib_internal]] function or a [stdlib_only] builtin. *)
val span_may_name_internal : Ast.span -> bool

(** Builtins only the standard library may reference, with the suggestion
    shown to user code instead: the reference-forging actor builtins, reached
    through the `Actor` wrappers that take a `Cap(Actor.Introspect)`. Enforced
    at name resolution ([Typecheck.infer_expr]'s [EVar] arm): a reference
    from a span outside the stdlib to a gated name that still resolves to
    the builtin (not to a user binding, see [env.gated_shadowed]) is an
    error. *)
val stdlib_only : (string * string) list ref

(** {1 Capabilities} *)

val cap_strict_ceiling : bool ref
val builtin_cap_table : (string * string) list

(** The qualified stdlib entry points of the gated rows ([Cap_ops.gated]),
    each with its builtin's [builtin_cap_table] capability: charged by the
    per-function capability closures, not by the diagnostic body scan. *)
val entry_cap_table : (string * string) list

(** [cap_subsumes broad narrow] — whether a grant of [broad] covers [narrow]. *)
val cap_subsumes : string -> string -> bool

val cap_path_of_names : Ast.name list -> string
val cap_paths_in_surface_ty : Ast.ty -> string list
val local_module_paths : env -> string list
val same_package_namespace : string -> string -> bool

(** {1 Builtin bindings and the base environment} *)

val locally_declared_names_of : Ast.decl list -> (string, unit) Hashtbl.t
val builtin_interface_bindings : (string * scheme) list
val builtin_bindings : (string * scheme) list

(** Variadic builtins: [(name, arg_ty, ret_ty, min_arity)].  Consulted by
    [Typecheck]'s application rule, the only place that knows a call's arity.
    See the definition for why fixed-arity [scheme] cannot express these. *)
val variadic_builtins : (string * ty * ty * int) list
val variadic_builtin : string -> (ty * ty * int) option
val prelude_collision_builtin_names : string list
val qualified_type_builtins : StringSet.t
val prelude_collision_iface_arities : (string * int) list
val noncallable_builtin_values : StringSet.t

(** [base_env ctx span_tys] is the environment a fresh module starts from. *)
val base_env : Err.ctx -> (Ast.span, ty) Hashtbl.t -> env
