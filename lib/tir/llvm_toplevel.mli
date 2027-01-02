(** Top-level LLVM emission: target configuration, function emission, the
    constructor-tag table, and the helpers the program emitter is built from.

    Interface for {!Llvm_toplevel}, added 2026-08-27 by the pass that gave the
    highest-churn compiler files one (see
    [specs/progress/2026-08-25-mli-interfaces-top-churn-files.md]).

    21 values were exported before this file existed; 18 were after it.
    [Llvm_toplevel] is not [include]d by anything, so hiding here is local and
    checkable.

    {2 What is hidden}

    Two values, each with an internal caller and no external one:
    [buffer_contains] (the text search behind {!atom_table_scan_hit}) and
    [native_triple] (the lazy host-triple probe behind {!target_triple}).

    {2 What stays}

    [build_ctor_info] has 15 referencing files; the [target_*] family is read
    by [bin/main.ml] and pinned in [llvm_emit.mli].

    {2 2026-12-21: the module driver moved out}

    [emit_module] is no longer here: it is {!Llvm_prepass.prepass},
    {!Llvm_unit.emit_unit} and {!Llvm_shared.emit_shared}, composed by
    {!Llvm_emit.emit_module}.  The helpers those three need are exported at
    the end of this file; [native_vec_param_idxs] is one of them, so only
    [buffer_contains] and [native_triple] remain hidden. *)

type arch = X86_64 | Arm64
type target_config =
    Native
  | LinuxGnu of { arch : arch; glibc_min : string; }
  | Wasm64Wasi
  | Wasm32Wasi
  | Wasm32Unknown
  | Js
(** [--pin-main]: emit `march_spawn_main_pinned` rather than
    `march_spawn_main`, so a compiled GUI program pins `main` to the process
    main thread on its own account instead of depending on MARCH_PIN_MAIN
    being set in the environment. Read by bin/main.ml for the CAS tag too:
    the choice changes the emitted binary. *)
val pin_main : bool ref

(** A March function built into a C library (`--export`): its name after
    lowering, its C symbol, and which arguments it borrows. *)
type c_export = { x_fn : string; x_symbol : string; x_borrowed : bool list }

val c_exports : c_export list ref
(** The functions [Llvm_shared] writes C entry points for, in place of a
    `main`.  Empty for every build but a `--export` one.  Driver-set. *)

val debug_info : bool ref
(** --debug-info: a DISubprogram (and [!dbg]) per emitted function plus the
    [!march.provenance] named metadata; off by default so the emitted text
    is byte-identical to before.  Driver-set; never set for REPL fragments. *)

val attach_call_dbg : string -> string
(** Text pass: give every call inside a `define … !dbg !N` body the location
    [!N+1] (the function's own line).  Exposed for tests. *)

(** Sanitizer builds: emit the checks that need compiled-code cooperation
    (the TRMC hole fill's null assertion). Set by bin/main.ml from the
    sanitize predicate. *)
val rc_checks : bool ref

val is_wasm_target : target_config -> bool
val is_wasm32 : target_config -> bool
external get_native_triple : unit -> string = "march_tir_native_triple"
val target_triple : target_config -> string
val target_is_linux : target_config -> bool
val zig_target : target_config -> string option
val target_ptr_size : target_config -> int
val target_ptr_ty : target_config -> string
val target_int_ty : target_config -> string
val emit_preamble : ?target:target_config -> ?repl:bool -> Buffer.t -> unit
val is_leaf_callee : string -> bool
val expr_has_call : Tir.expr -> bool
val emit_fn :
  emit_expr:(Llvm_ctx.ctx -> Tir.expr -> string * string) ->
  Llvm_ctx.ctx -> Tir.fn_def -> unit
val fn_declare_str : Tir.fn_def -> string
val emit_atom_show_table : ?jit:bool -> Llvm_ctx.ctx -> unit

(** The (registry key, release function) pairs the module's closure and actor
    allocations ask for (see the implementation). *)
val closure_drop_wants : Tir.tir_module -> (string * string) list

(** [define internal void @march_clo_drops_register()], registering the
    module's closure and actor releases with the runtime. *)
val clo_drop_registration :
  ?rec_drops:(string * string * string) list -> Tir.tir_module -> string

(** Stable actor-message constructor tags, ["<Actor>_Msg.<Ctor>" -> tag]
    (see the implementation's comment); [pins] as for {!variant_ctor_tags}. *)
val actor_msg_tag_table :
  pins:(string * string) list -> Tir.type_def list -> (string, int) Hashtbl.t

(** This compilation's [Migrate_msg_pins] over [types], as (old type
    declaration, `<Actor>_Msg`): the [pins] {!variant_ctor_tags} and
    [build_ctor_info] use by default. The `.schemas.json` writer passes it to
    {!actor_msg_tag_table} so the tags it records are the ones codegen
    installs. *)
val current_migrate_pins : Tir.type_def list -> (string * string) list

(** Per-constructor heap tags for a [type_def list], in declaration order,
    exactly as {!build_ctor_info} installs them: [type_name -> tag list].

    Exported for the REPL's heap pretty-printer, which reads a tag out of a
    live value and must map it back to a constructor name.  "tag = index in
    the ctor list" holds only for ordinary variants. Actor-message types are
    numbered by a stable hash of the qualified constructor name, and a
    `*_migrate_msg`'s old message type ([pins]: old type declaration ->
    `<Actor>_Msg`; default: this compilation's [Migrate_msg_pins]) takes its
    actor's tags by constructor name. Same-short-name colliding types are
    numbered from a global counter that walks the list front to back, so the
    caller must pass the SAME list in the SAME order the code being
    interpreted was compiled with.

    {!build_ctor_info} consumes this function, so the two cannot drift. *)
val variant_ctor_tags :
  ?pins:(string * string) list ->
  collision_set:(string, string list) Hashtbl.t ->
  Tir.type_def list ->
  (string, int list) Hashtbl.t

(** Map each user `extern` to its C symbol and signature in the ctx, so calls
    emit as direct C calls (shared with the REPL's fragment emitter). *)
val register_externs : Llvm_ctx.ctx -> Tir.extern_decl list -> unit

(** Append a `declare` for each user `extern` (and the helpers `blocking` /
    `raises` externs call) to a buffer already holding the preamble; returns
    the C symbols the preamble itself declared. *)
val emit_extern_declares :
  ?target:target_config -> Llvm_ctx.ctx -> Buffer.t -> Tir.extern_decl list ->
  (string, unit) Hashtbl.t

val build_ctor_info :
  Llvm_ctx.ctx -> Tir.tir_module -> unit

(** TIR verifier check 4 (representation invariants), the pure parts that
    [Llvm_shared.emit_shared] runs on the decisions emission committed to, under --verify-tir:
    4a, a type's encodings do not mix families ({!Llvm_ctx.repr_audit_flagged});
    4b, every recorded encoding of a type in a collision group is Boxed
    ([(type, [(payload, family, site)])]); 4c, a collision group's constructor
    tags are in the collision range and distinct.  Each returns
    [(type, finding)]. *)
val repr_mix_findings :
  (string * string list * string * (string * string * string) list) list ->
  (string * string) list
val collision_repr_findings :
  collision_set:(string, string list) Hashtbl.t ->
  (string * (string * string * string) list) list -> (string * string) list
val collision_tag_findings :
  collision_set:(string, string list) Hashtbl.t ->
  ctors:(string -> string list option) -> tag_of:(string -> int option) ->
  (string * string) list

(** {2 For the program emitter}

    Whole-program emission lives in {!Llvm_prepass}, {!Llvm_unit} and
    {!Llvm_shared} (composed by {!Llvm_emit.emit_module}); what follows is
    what those three call here and nothing else does. *)

(** Parameter indices [emit_fn] gives a native SIMD-vector TCO slot; the
    prepass publishes them to call sites. *)
val native_vec_param_idxs : Tir.fn_def -> int list

(** Clear the [--debug-info] metadata tables (once per program). *)
val dbg_reset : unit -> unit

(** The [--debug-info] module-level metadata block for every function
    [emit_fn] has emitted since {!dbg_reset}. *)
val dbg_module_block : unit -> string

(** The runtime symbols whose calls need the atom table. *)
val atom_table_callers : string list

(** Whether the atom table's call sites are found by searching the emitted
    text ([jit], or a user [extern] bound to one of the callers) rather than
    read from [Llvm_builtins.called_c_symbol]. *)
val atom_table_scans : jit:bool -> (string, string) Hashtbl.t -> bool

(** The text search: the ctx's emitted code calls one of the table's callers
    and does not already define the table. *)
val atom_table_scan_hit : jit:bool -> Llvm_ctx.ctx -> bool

(** The atom table's IR for the given names, to which it adds the runtime's
    own atoms ([:ok], [:error]).  [wasm32]: a nullary atom is also looked up
    by its 32-bit word ([Llvm_ctx.atom_word]). *)
val atom_table_ir :
  jit:bool -> native_rt:bool -> wasm32:bool -> (int64, string) Hashtbl.t -> string

(** wasm32: fails if two of the atoms share a 32-bit word. *)
val check_wasm32_atoms : (int64, string) Hashtbl.t -> unit

(** The function table's globals and end marker for the functions the given
    IR text defines; the second argument maps an LLVM name back to its TIR
    function.  [suffix] (default none) names the table of a unit other than
    the program's first: [@march_fn_table<suffix>], its length and a hidden
    [@march_text_end<suffix>]. *)
val fn_table_block : ?suffix:string -> string -> (string -> string option) -> string

(** Whether [fn] is a String module-level [let] emitted as a memoising
    accessor ([ptr @name()]) over [@name$init]. *)
val memoized_module_let : Llvm_ctx.ctx -> Tir.fn_def -> bool

(** The three checks above over what the emission just finished recorded
    (the representation audit) and the ctx's constructor tags. *)
val check4_findings : Llvm_ctx.ctx -> Tir.tir_module -> (string * string) list
