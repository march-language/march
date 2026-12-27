(** Program emission, part 1 of 3: the whole-program prepass.

    {!Llvm_emit.emit_module} is {!prepass}, then {!Llvm_unit.emit_unit} once,
    then {!Llvm_shared.emit_shared} (specs/plans/precompiled-stdlib-plan.md,
    S2).  With one unit the emitted text is byte for byte what the single
    function produced; [scripts/ir-oracle.sh] is the guard. *)

(** What emission needs to know about the whole program, computed before the
    first function body is emitted and not written afterwards.  [private]: only
    {!prepass} builds one. *)
type t = private {
  p_module : Tir.tir_module;
  p_target : Llvm_toplevel.target_config;
  p_emit_main : bool;
  p_hot_reload : Hot_reload.config option;
  p_hr_names : Hot_reload.Name_table.t;
  p_impl_hashes : (string, string) Hashtbl.t;
  p_hr_sig_hashes : (string, string) Hashtbl.t;
  p_cap_attrib : (string * string) list;
  p_cap_decls : (string * string) list;
  p_cap_manifest : string option;
  p_facts : Llvm_ctx.ctx;
  (** The fact tables, held in an emitter context whose accumulators are
      never used: constructor info, the kind table, top-level function
      signatures, externs, native-vector parameters, hot-reload names and
      hashes.  Read them; do not write them.  A unit emits through
      [Llvm_ctx.unit_ctx p_facts], which shares these tables and has fresh
      accumulators. *)
  p_type_decls : string;
  (** The [%T = type { … }] lines of the unboxed aggregates, which every
      module that mentions them must declare. *)
  p_mutual_groups : Tir.fn_def list list;
  p_mutual_fn_names : string list;
}

(** Resets the per-program process state (the representation audit, the
    debug-info tables, [Llvm_builtins]' called-symbol set) and computes the
    facts.  Emits nothing.  The arguments are {!Llvm_emit.emit_module}'s. *)
val prepass :
  ?fast_math:bool ->
  ?pmap_threshold:int ->
  ?target:Llvm_toplevel.target_config ->
  ?hot_reload:Hot_reload.config option ->
  ?impl_hashes:(string, string) Hashtbl.t ->
  ?remote_impl_hashes:(string, string) Hashtbl.t ->
  ?remote_sig_hashes:(string, string) Hashtbl.t ->
  ?hr_sig_hashes:(string, string) Hashtbl.t ->
  ?emit_main:bool ->
  ?cap_attrib:(string * string) list ->
  ?cap_decls:(string * string) list ->
  ?cap_manifest:string ->
  ?k_table:Kind.table -> Tir.tir_module -> t

(** What the unit path of a split program ({!Llvm_units}) may read of the
    prepass: [p] without the bodies of the program's functions and without
    the per-function implementation hashes (only {!Llvm_shared.emit_shared}
    reads those).  A unit is emitted from this and its own functions, so its
    text cannot depend on another unit's bodies, and [March_cas.Unit_key]
    hashes exactly this record.

    The mutual-TCO groups keep their bodies: a group is emitted whole by the
    unit that holds its first member ({!Llvm_unit.unit_groups}), and that
    unit's key hashes them. *)
val unit_view : t -> t
