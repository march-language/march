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
val emit_shared : Llvm_prepass.t -> Llvm_unit.unit_ir list -> string
