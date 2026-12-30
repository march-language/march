(** Program emission, part 2 of 3: one unit's functions (see {!Llvm_prepass}). *)

(** One unit's emitted IR, and what the program-level finaliser needs from
    its emission.  [emit_shared] reads units only through this record. *)
type unit_ir = {
  (* Globals and declares the bodies asked for as they were emitted: string
     constants, static closures, id caches, on-use declares. *)
  u_preamble : string;
  (* The function definitions and their aliases. *)
  u_body : string;
  (* Helpers emitted on demand: `$clo_wrap` trampolines, `__march_eq_*`,
     `__march_ifdispatch$*`. *)
  u_extra_fns : string;
  (* The constructor-name descriptor's definition ([Llvm_ctor_desc.flush]),
     "" when no site asked for it. *)
  u_ctor_desc : string;
  (* Every atom literal the bodies mention, hash and name. *)
  u_atom_names : (int64 * string) list;
  (* Only when a user `extern` binds one of the atom table's callers (their
     calls bypass [Llvm_builtins.mangle_extern]): the unit's text calls one. *)
  u_atom_table_scan : bool;
  (* Record shapes stamped with a deep drop ([Llvm_data.shape_drop_registrations]). *)
  u_rec_drops : (string * string * string) list;
  (* Slot-id globals the unit reads, name and global ([Llvm_ctx.hr_slot_id]):
     a hot patch's private cells, or a split program's shared constants. *)
  u_hr_so_slots : (string * string) list;
  (* The C symbols resolved through [Llvm_builtins.mangle_extern], sorted:
     with one unit, every symbol resolved by the time it was emitted; in a
     split program ([multi]), the symbols this unit's own emission resolved
     and no other's, so that the record can be kept and used again by a build
     that does not emit the unit ([Llvm_units.skip]). *)
  u_called_c_symbols : string list;
}

(** The mutual-TCO groups a unit with the functions named in [in_unit]
    emits: see {!emit_unit}. *)
let unit_groups ~(multi : bool) (p : Llvm_prepass.t) (in_unit : (string, unit) Hashtbl.t)
  : Tir.fn_def list list =
  List.filter (fun g ->
      if multi then
        (match g with
         | (fn : Tir.fn_def) :: _ -> Hashtbl.mem in_unit fn.Tir.fn_name
         | [] -> false)
      else
        List.exists (fun (fn : Tir.fn_def) -> Hashtbl.mem in_unit fn.Tir.fn_name) g)
    p.Llvm_prepass.p_mutual_groups

(** Emit one unit: [fns], and the mutual-TCO groups whose FIRST member is
    one of them (a group is one combined function plus a wrapper per member,
    so it is emitted whole, in one unit).  [multi]: the program has other
    units ([Llvm_units]). *)
let emit_unit ?(multi = false) ~emit_expr (p : Llvm_prepass.t) (fns : Tir.fn_def list) : unit_ir =
  let ctx = Llvm_ctx.unit_ctx p.Llvm_prepass.p_facts in
  let ctx = if multi then { ctx with Llvm_ctx.multi_unit = true } else ctx in
  (* In a split program the set of resolved C symbols is emptied for the
     unit and merged back afterwards: see [u_called_c_symbols]. *)
  let syms_before =
    if multi then begin
      let before = Llvm_builtins.called_c_symbols () in
      Llvm_builtins.reset_called_syms ();
      Some before
    end else None in
  let mutual_fn_names = p.Llvm_prepass.p_mutual_fn_names in
  let in_unit : (string, unit) Hashtbl.t = Hashtbl.create (List.length fns) in
  List.iter (fun (fn : Tir.fn_def) -> Hashtbl.replace in_unit fn.Tir.fn_name ()) fns;
  let mutual_groups = unit_groups ~multi p in_unit in
  (* Emit the combined function + wrappers for each mutual-TCO group.
     emit_expr is passed as a labeled callback (de-cycling move, Wave 3
     Task 6, chunk 2 — same pattern as Llvm_case.emit_case in Task 5). *)
  List.iter (Llvm_tco.emit_mutual_tco_group ~emit_expr ctx) mutual_groups;

  (* Skip emitting prelude wrapper functions whose runtime name is already
     declared in the preamble.  Only filter short unqualified names that map
     to march_* builtins — not user-defined qualified names like "CapDemo.main".
     Also skip functions that are members of a mutual-TCO group — those were
     already emitted (as wrappers) by emit_mutual_tco_group above. *)
  let preamble_declared = ["panic"; "panic_"; "todo_"; "unreachable_";
                           "println"; "print"; "print_stderr"; "io_read_line"; "read_line";
                           "io_read_byte"; "read_byte"] in
  let migrate_suffix = "_migrate_state" in
  let migrate_suffix_len = String.length migrate_suffix in
  List.iter (fun fn ->
      if List.mem fn.Tir.fn_name preamble_declared then ()
      else if List.mem fn.Tir.fn_name mutual_fn_names then ()
      else begin
        let fname = fn.Tir.fn_name in
        let flen = String.length fname in
        Llvm_toplevel.emit_fn ~emit_expr ctx fn;
        if String.ends_with ~suffix:Tir_names.actor_on_stop_suffix fname then begin
          let actor = String.sub fname 0 (flen - String.length Tir_names.actor_on_stop_suffix) in
          let alias = "__on_stop_" ^ String.map (fun c -> if c = '.' then '_' else c) actor in
          Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
            "@%s = alias void (ptr), ptr @%s\n" alias (Llvm_builtins.mangle_extern fname))
        end;
        (* Phase 5: for migrate_state functions, export a __migrate_<Actor>
           alias so march_reload.c can dlsym it without knowing the full
           mangled March name.
           Convention: fn counter_migrate_state inside mod MyApp →
             TIR name "MyApp.counter_migrate_state"
             → strip "_migrate_state" → "MyApp.counter"
             → last dot-component → "counter"
             → capitalize first letter → "Counter"
             → alias "@__migrate_Counter"
           The march_reload.c runtime forms the same name by stripping
           "_dispatch" from the ACTIVATE name "Counter_dispatch". *)
        (* DD step 6 (plan II.4.8): the generated message-migration wrapper
           `<actor>_migrate_msg__hcr` (Desugar_migrate) is exported as
           @__migrate_msg_<Actor>, found by march_reload.c the same way.  The
           runtime calls it as fn(old_msg, none) with two pointer-sized
           words; the alias carries the wrapper's own emitted types (a
           message is a ptr or a tagged i64, both integer-register words). *)
        if Tir_names.is_migrate_msg_wrapper_name fname then begin
          let sfx = Tir_names.migrate_msg_wrapper_suffix in
          let before = String.sub fname 0 (flen - String.length sfx) in
          let last = match String.rindex_opt before '.' with
            | None -> before
            | Some i -> String.sub before (i + 1) (String.length before - i - 1) in
          if last <> "" then begin
            let actor = String.capitalize_ascii last in
            let ret = Llvm_ctx.llvm_ret_ty ctx fn.Tir.fn_ret_ty in
            (* The bare type: parameter attributes (nonnull, ...) are not
               valid in an alias's function type. *)
            let bare t = match String.index_opt t ' ' with
              | Some i -> String.sub t 0 i | None -> t in
            let ps = List.map (fun (v : Tir.var) ->
                bare (Llvm_ctx.llvm_param_ty ~k_table:ctx.Llvm_ctx.k_table v.Tir.v_ty))
                fn.Tir.fn_params in
            Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
              "@__migrate_msg_%s = alias %s (%s), ptr @%s\n"
              actor ret (String.concat ", " ps) (Llvm_builtins.mangle_extern fname))
          end
        end;
        (* M10: the live-data check Desugar_migrate_check generates beside
           migrate_state, exported as @__migrate_check_<Actor> (ptr -> ptr:
           the old state in, a String verdict out) for march_reload.c. *)
        if Tir_names.is_migrate_check_name fname then begin
          let sfx = Tir_names.migrate_check_suffix in
          let before = String.sub fname 0 (flen - String.length sfx) in
          let last = match String.rindex_opt before '.' with
            | None -> before
            | Some i -> String.sub before (i + 1) (String.length before - i - 1) in
          if last <> "" then
            Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
              "@__migrate_check_%s = alias ptr (ptr), ptr @%s\n"
              (String.capitalize_ascii last) (Llvm_builtins.mangle_extern fname))
        end;
        if flen > migrate_suffix_len
           && String.sub fname (flen - migrate_suffix_len) migrate_suffix_len = migrate_suffix
        then begin
          (* Take the part before _migrate_state, then extract the last
             dot-separated component (strips module prefix), then capitalize
             the first letter to recover the actor name. *)
          let before_suffix = String.sub fname 0 (flen - migrate_suffix_len) in
          let last_component =
            match String.rindex_opt before_suffix '.' with
            | None   -> before_suffix
            | Some i -> String.sub before_suffix (i + 1)
                          (String.length before_suffix - i - 1)
          in
          if last_component <> "" then begin
            let actor_name =
              (String.uppercase_ascii (String.sub last_component 0 1))
              ^ (String.sub last_component 1 (String.length last_component - 1))
            in
            let alias_name   = "__migrate_" ^ actor_name in
            let llvm_fn_name = Llvm_builtins.mangle_extern fname in
            (* LLVM alias: same signature as migrate_state (ptr → ptr) *)
            Buffer.add_string ctx.Llvm_ctx.buf (Printf.sprintf
              "@%s = alias ptr (ptr), ptr @%s\n" alias_name llvm_fn_name)
          end
        end
      end
    ) fns;
  let ctor_desc = Buffer.create 256 in
  Llvm_ctor_desc.flush ctx ctor_desc;
  let atom_table_scan =
    Llvm_toplevel.atom_table_scans ~jit:false ctx.Llvm_ctx.extern_map
    && Llvm_toplevel.atom_table_scan_hit ~jit:false ctx in
  let called = List.sort String.compare (Llvm_builtins.called_c_symbols ()) in
  Option.iter Llvm_builtins.note_called_c_symbols syms_before;
  { u_preamble = Buffer.contents ctx.Llvm_ctx.preamble;
    u_body = Buffer.contents ctx.Llvm_ctx.buf;
    u_extra_fns = Buffer.contents ctx.Llvm_ctx.extra_fns;
    u_ctor_desc = Buffer.contents ctor_desc;
    u_atom_names =
      Hashtbl.fold (fun h n acc -> (h, n) :: acc) ctx.Llvm_ctx.atom_names [];
    u_atom_table_scan = atom_table_scan;
    u_rec_drops = Llvm_data.shape_drop_registrations ctx;
    u_hr_so_slots =
      Hashtbl.fold (fun n g acc -> (n, g) :: acc) ctx.Llvm_ctx.hr_so_slots [];
    u_called_c_symbols = called }

