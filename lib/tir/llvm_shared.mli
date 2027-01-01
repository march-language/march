(** Program emission, part 3 of 3: what exists once per program (see
    {!Llvm_prepass}). *)

(** The whole module's text: the target preamble and extern declares, the
    units' globals and bodies, the entry point and its registrations, the
    units' on-demand helpers, the atom table, capability markers, the
    function table and (under [--debug-info]) the metadata block.

    Still read from process state rather than from [unit_ir], because moving
    them would renumber output or needs runtime support that is not there yet:
    the function table (a scan of the assembled text for [define] lines), the
    debug-info metadata ids and [attach_call_dbg]'s text pass, the
    representation audit, and the symbols this function itself resolves
    through [Llvm_builtins.mangle_extern]. *)
val emit_shared :
  ?foreign:Llvm_unit.unit_ir list -> Llvm_prepass.t -> Llvm_unit.unit_ir list -> string
(** [foreign]: the program's units emitted into other LLVM modules
    ([Llvm_units]).  Their text is not placed in the result; the program-wide
    tables (capability markers, the atom table) still cover them, and the
    given units' on-demand helpers move after the function table's end
    marker.  Empty by default, and then the text is unchanged. *)

val fn_table_predicted : Llvm_prepass.t -> bool
(** Whether [emit_shared] will give this program a function table, known
    before any unit is emitted.  [Llvm_units.emit] checks it against what
    [emit_shared] did. *)

(** `()`, which lowering writes both as [TUnit] and as the empty tuple. *)
val is_unit_ty : Tir.ty -> bool
