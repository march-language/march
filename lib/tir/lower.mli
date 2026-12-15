(** AST → TIR lowering: orchestrator and public entry points.

    See [lower.ml]'s module doc for the full description of the pass and of the
    Wave-3 split into [Lower_state] / [Lower_types] / [Lower_match] /
    [Lower_decls] / [Lower_actor] / [Lower_tests].

    Historically this file re-exported nearly all of those five modules'
    surfaces bare, so external callers could keep writing [Lower.x]. In
    practice only the handful of values below are used from outside; the rest
    of the re-export block stays available to in-library callers under its
    defining module's own name ([Lower_state.fresh_name], [Lower_types.unknown_ty],
    [Lower_decls.lower_fn_def], …), which is where new code should reach for it.
    Anything genuinely needed from outside should be added here deliberately. *)

module Ast = March_ast.Ast
module Typecheck = March_typecheck.Typecheck

(** Re-exported from [Lower_state] with its definition visible, so callers can
    build and pattern-match an env without naming [Lower_state]. *)
type env = Lower_state.env = {
  type_map : (Ast.span, Typecheck.ty) Hashtbl.t option;
  current_module_aliases : (string, string) Hashtbl.t;
  mod_prefix : string;
  collision_set : (string, string list) Hashtbl.t;
}

val empty_env : env

(** {1 Entry point} *)

(** Lazy lowering of stdlib fn bodies (see [lower_module]).
    [lz_extra_roots ()]: the functions the passes between lowering and the
    pre-mono prune may add calls of (e.g. [Auth_rt.minted_callees]). *)
type lazy_bodies = {
  lz_extra_roots : unit -> string list;
}

val lower_module :
  ?type_map:(Ast.span, Typecheck.ty) Hashtbl.t ->
  ?stdlib_context:Ast.decl list ->
  ?test_mode:bool ->
  ?hot_reload:bool ->
  ?shadow_builtins:bool ->
  ?resumable:bool ->
  ?launch:bool ->
  ?lazy_bodies:lazy_bodies ->
  ?library_root:(string -> bool) -> Ast.module_ -> Tir.tir_module
(** [lazy_bodies] (default: none, eager): lower a stdlib module fn's body only
    when [Dce_pre_mono.walk] reaches it from the pre-mono prune's roots plus
    [lz_extra_roots ()] (asked once Pass 2 is done), and leave the others as
    stubs ([Tir_names.unlowered_marker]) that the prune removes.  The emitted
    program is the same as eager lowering's.  Only for a pipeline that runs
    the prune on this module with nothing in between that could reach a stub:
    the native compile and file checks pass it (bin/main.ml). Ignored with
    [test_mode], [hot_reload], [resumable] or a [stdlib_context].

    [library_root] supplies fallback roots for lazy lowering if there is
    no entry point or other ordinary DCE root. The caller must pass the
    same roots to the pre-mono prune.

    [launch] (default [false]): the module is a program, so its entry calls
    [Authority.launch_init] with `main`'s request first (ocap phase 4): at
    the front of [main], or of the setup_all block of a test binary.  The
    program pipelines pass [true]; REPL fragments and analyses do not.

    [shadow_builtins] (default [true]): lower an entry-file top-level fn named
    like a builtin with its own C symbol under a distinct name
    ([Tir_names.builtin_shadow_name]) so codegen does not emit it as that
    symbol.  The REPL JIT passes [false]: it binds each fragment's fns by
    their bare name through closure slots and has its own handling for names
    the runtime defines. *)

(** {1 Piecewise lowering}

    The REPL JIT and the eval/JS pipelines lower fragments rather than whole
    modules, and need the type converters and the prelude ADTs directly. *)

(** [resumable] (default [false]): keep this module's lowering state so
    [lower_more] can lower further top-level [fn]s against it.

    [lower_more decls]: lower [decls] (top-level [fn]s; anything else is
    ignored) as if declared at the end of the last [~resumable:true] module,
    with its names, imports, aliases, interface impls and top-level lets.
    Returns their fns plus the stdlib/library fns lowering them first reached,
    and any types those brought.  The [type_map] given to that [lower_module]
    must hold the new decls' spans.  Raises [Failure] if no module is
    resumable (a later [lower_module] call ends the previous one's state). *)
val lower_more : Ast.decl list -> Tir.fn_def list * Tir.type_def list

val lower_ty : Ast.ty -> Tir.ty
val convert_ty : Typecheck.ty -> Tir.ty

val lower_type_def :
  Ast.name -> Ast.name list -> Ast.type_def -> Tir.type_def option

(** The compiler's always-injected prelude ADTs (Option/Result/List). *)
val builtin_type_defs : Tir.type_def list

val collect_type_names :
  prefix:string -> Tir.type_def list -> Ast.decl list -> Tir.type_def list

(** Interface-method dispatch table, consulted after lowering by [Mono] and by
    the JIT/JS drivers. *)
val get_iface_methods : unit -> (string, (string * string) list) Hashtbl.t

(** A function's `needs` clause as the run-time frames see it
    ([Auth_rt]): the name its frame reports, the clause as canonical scope
    text, and whether it carries a scope. *)
type fn_needs = Lower_state.fn_needs = {
  fnn_name : string;
  fnn_text : string;
  fnn_scoped : bool;
}

(** Final TIR fn name -> its `needs` clause, for every fn the last
    [lower_module] lowered that has one ([Auth_rt.frames]'s input). *)
val fn_needs_tbl : (string, fn_needs) Hashtbl.t

(** Layer fn name -> its [restrict] block, for every [restrict] the last
    [lower_module] lowered ([Auth_rt.restricts]'s input). *)
val restrict_sites : (string, Lower_state.restrict_site) Hashtbl.t

(** How many [mock] blocks the last [lower_module] lowered (ocap phase 7). *)
val mock_sites : int ref

(** Final TIR fn name -> its package's grant, for every fn the last
    [lower_module] lowered that a granted dependency package defines
    ([Auth_rt.grants]'s input; empty without a grants file). *)
val fn_grant_tbl : (string, Lower_state.fn_grant) Hashtbl.t

(** {1 Cross-run state}

    Lowering keeps module-level tables; a driver that lowers more than once in
    a process (REPL, test harness, snapshot runner) must be able to reset and
    to reach the accumulated definitions. *)

val reset_counter : unit -> unit
val _fns_ref : Tir.fn_def list ref ref
val _types_ref : Tir.type_def list ref ref
val _lowered_modules : (string, unit) Hashtbl.t ref

(** Forward reference to the lazy stdlib-module loader, installed by this
    module at load time. *)
val _ensure_module_lowered : (env -> string -> unit) ref

(** Alias-resolution state. [test/test_codegen.ml] drives these directly to
    reproduce the cross-module qualified-alias hijack (see that test's comment);
    a caller that resets them must reset all three together. *)

val _fn_param_types : (string, Tir.ty) Hashtbl.t
val _use_aliases : (string, string) Hashtbl.t ref
val _module_aliases : (string, string) Hashtbl.t ref
val with_current_module_fns : string list -> (unit -> 'a) -> 'a
val resolve_use_alias : env -> string -> string

(** {1 Re-exports kept only to stay compilable}

    These three have no caller anywhere — inside this module, elsewhere in
    [march_tir], or outside it. They are re-export bindings of
    [Lower_state]/[Lower_decls] values, and hiding them turns them into
    unused-value errors under the project's warnings-as-errors. Declaring them
    keeps this change to "add a file, touch no code"; deleting the three
    [let] lines in [lower.ml] and these three [val]s together is a separate,
    equally safe follow-up. *)

val nonexhaustive_panic : unit -> Tir.expr
val lower_fn_def : Lower_state.env -> Ast.fn_def -> Tir.fn_def
val rename_tir_vars : string -> string list -> Tir.fn_def -> Tir.fn_def
