(* lib/jit/repl_jit.mli *)

(** Persistent state for the compiled REPL. *)
type t

(** Which code-generation pipeline the REPL JIT uses for a fragment.
    [`Clang] emits a .so and dlopens it; [`Orc] parses IR directly into an
    in-process LLJIT. See [current_backend] / [set_backend_for_tests]. *)
type backend = [ `Clang | `Orc ]

(** The backend that will be used for the next fragment. Resolved lazily
    on first use (env var, else ORC iff libLLVM is present, else clang) and
    cached; see [repl_jit.ml] for the exact resolution order. *)
val current_backend : unit -> backend

(** Test-only override of the resolved backend, e.g. to run the same test
    against both backends. *)
val set_backend_for_tests : backend -> unit

(** A fragment's typecheck (re-run by every lowering entry point) found
    errors; carries the rendered messages. Distinct from [Failure], which the
    REPL treats as "fall back to the interpreter". *)
exception Typecheck_failed of string

(** A REPL input panicked at run time ([run_expr], or a [let]'s
    [run_decl]); carries "panic: <msg>".  The session goes on. *)
exception Fragment_panicked of string

(** Create a JIT context.
    [runtime_so] is the path to the pre-compiled march_runtime.so.
    [clang] is the clang binary path (default "clang").
    [extra_libs]: shared libraries to load globally after the runtime, so
    compiled fragments resolve their symbols: the FFI shim holding a
    project's `extern` C functions (`--ffi-c`/`--ffi-link`). *)
val create : runtime_so:string -> ?clang:string -> ?extra_libs:string list -> unit -> t

(** Number of IR fragments compiled so far in this session.  Exposed for
    tests: it lets them assert that an identical :reset-style replay of a
    declaration takes the skip fast path (count unchanged) rather than
    recompiling. *)
val fragment_count : t -> int

(** Compile and execute a REPL expression.
    Returns the LLVM IR return type and a string representation of the result.
    Raises [Failure] on compile or link error. *)
val run_expr :
  t ->
  tc_env:March_typecheck.Typecheck.env ->
  March_ast.Ast.module_ ->
  March_tir.Tir.ty * string

(** Compile and execute a REPL declaration (let binding or function def).
    [is_fn_decl]: true if the original input was a DFn, false for DLet.
    [bind_name]: the variable/function name being bound.
    Updates the JIT state with the new binding.
    Raises [Failure] on compile or link error. *)
val run_decl :
  ?source:string ->
  t ->
  tc_env:March_typecheck.Typecheck.env ->
  is_fn_decl:bool ->
  bind_name:string ->
  March_ast.Ast.module_ ->
  unit

(** Pre-compile stdlib functions to a cached .so in ~/.cache/march/.
    [content_hash] is a hex string derived from the stdlib source content
    (see [Repl.stdlib_content_hash]).  Uses a source-level hash so that
    cache hits are handled without TIR lowering.
    After this call all stdlib functions are marked as already compiled,
    so subsequent JIT fragments don't need to re-emit them. *)
val precompile_stdlib :
  t ->
  content_hash:string ->
  stdlib_decls:March_ast.Ast.decl list ->
  type_map:(March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t ->
  unit

(** Register a user-declared type (DType) so that subsequent [run_expr] calls
    can pretty-print values of that type.  Type declarations are evaluated in
    the tree-walking interpreter and never reach the JIT via [run_decl]; this
    function bridges the gap by lowering the AST type into TIR and storing it
    in the JIT context's type table. *)
val register_user_type_decl : t -> March_ast.Ast.decl -> unit

(** Compile a :load-ed DMod's functions into the JIT dylib so ORC can resolve
    module-qualified names (e.g. Counter.create) in subsequent REPL fragments.
    [tc_env] must be the type environment before the DMod was added.
    Silently ignores non-DMod decls. *)
val register_module_decl :
  t ->
  tc_env:March_typecheck.Typecheck.env ->
  March_ast.Ast.decl ->
  unit

(** Record a `use` typed at the prompt so later fragments lower its names to
    the qualified functions this session has compiled. *)
val register_use : t -> March_ast.Ast.use_decl -> unit

(** Whole-program JIT — the engine behind `march --jit file.march`.

    Lowers the user module (the stdlib prelude must already be in place via
    [precompile_stdlib]), compiles it through the active backend, and runs
    [main] the way the native build does: [march_spawn_main] on a thunk that
    supplies one erased (null) capability per declared parameter, then
    [march_run_scheduler].  [tc_env] is the pre-user typecheck environment
    (the stdlib seed env).

    Does NOT propagate [main]'s value as the process exit code — neither does
    the native build, whose `@main` returns a hard 0.

    A module with no [main] is a no-op returning [()] — the interpreter is
    silent and exits 0 for such a file, and --jit must not differ.  Detected
    before any emission or scheduler spawn.

    Raises [Failure] on compile or link error; [bin/main.ml]'s --jit arm turns
    that into one `march --jit: <msg>` line and exit 1, never a backtrace. *)
val run_program :
  t ->
  tc_env:March_typecheck.Typecheck.env ->
  March_ast.Ast.module_ ->
  unit

(** A type name the program [decls] declares twice or more that is also a
    variant of the standard library: [run_program] must not run that program. *)
val doubly_shadowed_variant :
  stdlib:March_ast.Ast.decl list -> March_ast.Ast.decl list -> string option

(** Clean up: close all open dl handles, remove temp files. *)
val cleanup : t -> unit

(** {2 Shell fragments}  (R6 of specs/plans/2026-09-28-observe-recon-shell-plan.md)

    Compile shell input into self-contained fragment .so files for a running
    node (runtime/march_shell.c) instead of running them here. *)

(** The name of the function a shell fragment module defines for its input. *)
val shell_entry_fn : string

(** A context for shell fragments: no runtime is loaded in this process. *)
val create_shell : ?clang:string -> unit -> t

(** The first slot of the range the node gave this session. *)
val shell_set_slot_base : t -> int -> unit

(** Bind [name] to the next slot, of TIR type [ty], for later inputs. *)
val shell_bind_slot : t -> name:string -> ty:March_tir.Tir.ty -> int

(** Bind [name] to an existing [slot] (replacing that slot's other binding). *)
val shell_name_slot : t -> name:string -> slot:int -> ty:March_tir.Tir.ty -> unit

type shell_fragment = {
  sf_so    : string;
  sf_entry : string;
  sf_ret   : March_tir.Tir.ty;
  sf_caps  : string list;  (** the capabilities its code uses, sorted *)
  sf_skew  : string list;  (** with [~force]: the differing declarations the
                               input reaches (it was checked read-only);
                               [] for an input that reaches none *)
}

(** Lower the program for [shell_compile], once per session; call it at
    session start so no input pays for it.  Later calls return at once. *)
val shell_lower_program :
  t -> program_name:string ->
  program_decls:March_ast.Ast.decl list ->
  program_type_map:(March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t ->
  unit

(** True on a macOS host.  Exported for the shell-triple tests, which pick
    a host-native triple. *)
val is_macos : unit -> bool

(** The clang target flags for the node's HELLO triple, as
    [(target_is_mac, flags)].  Raises [Failure] on a triple
    [Jit_emit.triple_ok] rejects (HELLO is unauthenticated and the flags
    reach a [Sys.command] line) and on a macOS triple on a non-macOS host.
    [None], [""] and ["unknown"] give no flag. *)
val shell_target_flags : triple:string option -> bool * string

(** Typecheck and compile one input (a module whose [main] is the input)
    against the program the node runs.  [store_as] makes it an init fragment
    that stores its value in that slot.  With [ident], an input reaching
    code that differs from the node's build is refused; with [force] too,
    one reaching only differing code (no differing type or constructor tags)
    compiles if it is read-only ([Shell_ident.not_read_only]), and its
    [sf_skew] names them. *)
val shell_compile :
  ?triple:string ->
  ?ident:Shell_ident.check ->
  ?force:bool ->
  t ->
  tc_env:March_typecheck.Typecheck.env ->
  program_name:string ->
  program_decls:March_ast.Ast.decl list ->
  program_type_map:(March_ast.Ast.span, March_typecheck.Typecheck.ty) Hashtbl.t ->
  ?store_as:int ->
  March_ast.Ast.module_ ->
  shell_fragment
