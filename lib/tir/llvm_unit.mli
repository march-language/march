(** Program emission, part 2 of 3: one unit's functions (see {!Llvm_prepass}). *)

(** One unit's emitted IR, and what the program-level finaliser needs from
    its emission.  {!Llvm_shared.emit_shared} reads units only through this
    record, never through the emitter context that produced them. *)
type unit_ir = {
  u_preamble : string;
  (** Globals and declares the bodies asked for as they were emitted: string
      constants, static closures, id caches, on-use declares. *)
  u_body : string;
  (** The function definitions and their aliases. *)
  u_extra_fns : string;
  (** Helpers emitted on demand: [$clo_wrap] trampolines, [__march_eq_*],
      [__march_ifdispatch$*]. *)
  u_ctor_desc : string;
  (** The constructor-name descriptor's definition ([Llvm_ctor_desc.flush]),
      [""] when no site asked for it. *)
  u_atom_names : (int64 * string) list;
  (** Every atom literal the bodies mention, hash and name. *)
  u_atom_table_scan : bool;
  (** Only when a user [extern] binds one of the atom table's callers (their
      calls bypass [Llvm_builtins.mangle_extern]): the unit's text calls one. *)
  u_rec_drops : (string * string * string) list;
  (** Record shapes stamped with a deep drop
      ([Llvm_data.shape_drop_registrations]). *)
  u_hr_so_slots : (string * string) list;
  (** A hot patch's slot-id cells, name and global ([Llvm_ctx.hr_slot_id]). *)
  u_called_c_symbols : string list;
  (** The C symbols resolved through [Llvm_builtins.mangle_extern] by the
      time the unit was emitted, sorted. *)
}

(** Emit [fns], and the mutual-TCO groups whose members they are, through a
    fresh [Llvm_ctx.unit_ctx] over the prepass facts.  [multi] (default
    false): the program has other units, so on-demand helpers are
    [linkonce_odr] and a mutual-TCO group is emitted only with its first
    member. *)
val emit_unit :
  ?multi:bool ->
  emit_expr:(Llvm_ctx.ctx -> Tir.expr -> string * string) ->
  Llvm_prepass.t -> Tir.fn_def list -> unit_ir
