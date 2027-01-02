(** The pre-emit key of a unit of a split build: a key computed BEFORE the
    unit's LLVM IR is emitted, such that two units with the same key (and the
    same traced reads, below) are emitted to the same text
    (specs/progress/2026-12-26-emit-skip.md).

    The object store's own key is the unit's IR text ([Object_store.key]),
    so the text had to be emitted before the store could say it has the
    object.  With this key, [March_tir.Llvm_units.emit_units] leaves out a
    unit whose record ([Object_store.get_record]) a previous build stored.

    {1 What a unit's text is a function of}

    [Llvm_units.emit_units] emits a unit other than the shared one from
    exactly these, and each is in the key:

    + {b The unit's own functions}: its part of the program and the
      mutual-TCO groups it emits, whole ([own_digest]).  With them, what the
      unwind planner recorded for their calls ([Unwind.releases] is keyed by
      the call node, so it is found by walking the bodies).
    + {b The unit view of the prepass} ([Llvm_prepass.unit_view]): the
      program without function bodies (every signature, in order; types,
      externs, tests), the emitter's fact tables, the target and build
      switches ([program_parts]).  Hashed whole.  The view has no other
      unit's body in it, so a unit's text cannot depend on one.
    + {b Process state outside the view} that emission reads: the tables
      earlier passes leave for it (borrowed parameters, unwind pads,
      hot-reload slots, ...; listed in [process_parts]).  Hashed whole.
    + {b The unit's number and whether the program has function tables}
      (the init function's name, the function table's suffix).
    + {b The driver's switches} ([extra]): the compiler's identity and every
      flag that changes emitted code, as the binary cache already keys them.

    One kind of table is not hashed whole: source positions
    ([March_tir.Provenance]), which move with every edited line.  They are
    {e traced} ([March_tir.Emit_trace]): the record of a unit lists every
    lookup its emission made and a digest of the answer, and the record is
    used only when each lookup answers the same now.

    {1 What this costs}

    Everything hashed whole misses for every unit when it changes: an edit
    that adds or removes a function, a lambda, a specialisation or a type, or
    that changes a signature, a borrow mode or which functions have unwind
    pads.  Such a build emits every unit, as before, and the object store
    still matches the texts that did not change.  An edit inside function
    bodies that changes none of those leaves every other unit's key alone. *)

module T = March_tir

let marshal (v : 'a) : string = Marshal.to_string v [ Marshal.No_sharing ]

(* A table's bindings in a fixed order: two tables with the same bindings
   give the same bytes whatever order they were filled in. *)
let sorted (h : ('a, 'b) Hashtbl.t) : ('a * 'b) list =
  List.sort compare (Hashtbl.fold (fun k v acc -> (k, v) :: acc) h [])

let tbl (h : ('a, 'b) Hashtbl.t) : string = marshal (sorted h)

(** The emitter context's fields, each named: a field is either an input of
    emission, and in the result, or an accumulator that
    [Llvm_ctx.unit_ctx] replaces for every unit, and ignored here.  The
    pattern has no wildcard, so a new field does not compile until it is put
    in one list or the other ([test/test_emit_skip.ml] checks the second list
    against [unit_ctx]: a table left out here that units share would be an
    input nobody hashed). *)
let ctx_split (ctx : T.Llvm_ctx.ctx) : (string * string) list * Obj.t list =
  let { T.Llvm_ctx.
        (* Replaced by [unit_ctx]: a unit starts with its own.  The tables
           and buffers among them are returned too, for the test. *)
        buf; preamble; call_tag_globals; ctr = _; blk = _; str_ctr = _;
        unwind_pad = _; cur_block = _; var_slot; local_names; emitted_wraps;
        static_clos; extra_fns; emitted_eq_fns; emitted_dispatch_fns;
        unknown_decls; hr_so_slots; var_llvm_ty; reuse_orphan_boxes;
        settled_tokens;
        let_alias; atom_table_defined = _; rec_shape_globals; ctor_desc_globals = _;
        ctor_desc_ids; ctor_desc_insts; ctor_desc_inst_rows; atom_names;
        (* Inputs. *)
        ctor_info; top_fns; top_fn_ret_ty; top_fn_nparams; top_fn_param_tys;
        native_vec_params; zero_arg_fns; field_map; ret_ty; fast_math; pmap_threshold;
        type_defs; k_table; collision_set; poly_ctors; type_params; session_wraps;
        extern_map; blocking_externs; raises_externs; repl_slot_fns; unqualified_fns;
        hr_config; hr_names; hr_cur_module; hr_cur_fn; tco_fn_name; cur_emit_fn;
        owned_closure; tco_loop_label; tco_param_info; tco_stack_save; tco_in_tail;
        norm_ret_pos; tco_dup_bound; tco_defer_slot; mutual_tco_group; mutual_tco_tag_slot;
        mutual_tco_loop_label; mutual_tco_fn_params; mutual_tco_fn_tags;
        mutual_tco_stack_save; repl; wasm32; shape_meta; native_rt; remote_impl_hashes;
        remote_sig_hashes; hr_sig_hashes; multi_unit; compile_so } = ctx in
  let own =
    [ Obj.repr buf; Obj.repr preamble; Obj.repr call_tag_globals; Obj.repr var_slot;
      Obj.repr local_names; Obj.repr emitted_wraps; Obj.repr static_clos; Obj.repr extra_fns;
      Obj.repr emitted_eq_fns; Obj.repr emitted_dispatch_fns; Obj.repr unknown_decls;
      Obj.repr hr_so_slots; Obj.repr var_llvm_ty; Obj.repr reuse_orphan_boxes;
      Obj.repr settled_tokens;
      Obj.repr let_alias; Obj.repr rec_shape_globals; Obj.repr ctor_desc_ids;
      Obj.repr ctor_desc_insts; Obj.repr ctor_desc_inst_rows; Obj.repr atom_names ] in
  ([ "ctx.ctor_info", tbl ctor_info;
    "ctx.top_fns", tbl top_fns;
    "ctx.top_fn_ret_ty", tbl top_fn_ret_ty;
    "ctx.top_fn_nparams", tbl top_fn_nparams;
    "ctx.top_fn_param_tys", tbl top_fn_param_tys;
    "ctx.native_vec_params", tbl native_vec_params;
    "ctx.zero_arg_fns", tbl zero_arg_fns;
    "ctx.field_map", tbl field_map;
    "ctx.type_defs", marshal type_defs;
    "ctx.k_table", T.Kind.facts k_table;
    "ctx.collision_set", tbl collision_set;
    "ctx.poly_ctors", tbl poly_ctors;
    "ctx.type_params", tbl type_params;
    "ctx.session_wraps",
    marshal (Option.map (fun (w : T.Llvm_ctx.session_wraps) ->
        (sorted w.T.Llvm_ctx.sw_defined, sorted w.T.Llvm_ctx.sw_pending)) session_wraps);
    "ctx.extern_map", tbl extern_map;
    "ctx.blocking_externs", tbl blocking_externs;
    "ctx.raises_externs", tbl raises_externs;
    "ctx.repl_slot_fns", tbl repl_slot_fns;
    "ctx.unqualified_fns", tbl unqualified_fns;
    "ctx.hr_config", marshal hr_config;
    "ctx.hr_names", marshal (T.Hot_reload.Name_table.names hr_names);
    "ctx.remote_impl_hashes", tbl remote_impl_hashes;
    "ctx.remote_sig_hashes", tbl remote_sig_hashes;
    "ctx.hr_sig_hashes", tbl hr_sig_hashes;
    (* Scalars, and the per-function scratch fields as the prepass left
       them (each function sets its own before it reads them). *)
    "ctx.scalars",
    marshal (ret_ty, fast_math, pmap_threshold, hr_cur_module, hr_cur_fn, tco_fn_name,
             cur_emit_fn, owned_closure, tco_loop_label, tco_param_info, tco_stack_save,
             (tco_in_tail, norm_ret_pos, tco_dup_bound, tco_defer_slot, mutual_tco_group,
              mutual_tco_tag_slot, mutual_tco_loop_label, mutual_tco_fn_params,
              mutual_tco_fn_tags, mutual_tco_stack_save, repl, wasm32, shape_meta, native_rt,
              multi_unit, compile_so)) ],
   own)

let ctx_parts (ctx : T.Llvm_ctx.ctx) : (string * string) list = fst (ctx_split ctx)

(** The tables and buffers of [ctx] that {!ctx_parts} leaves out as a
    unit's own.  Each must be a different value in every unit's context. *)
let ctx_own_containers (ctx : T.Llvm_ctx.ctx) : Obj.t list = snd (ctx_split ctx)

(** The unit view of the prepass, field by field (no wildcard). *)
let view_parts (view : T.Llvm_prepass.t) : (string * string) list =
  let { T.Llvm_prepass.p_module; p_target; p_emit_main; p_hot_reload; p_hr_names;
        p_impl_hashes; p_hr_sig_hashes; p_cap_attrib; p_cap_decls; p_cap_manifest;
        p_facts; p_type_decls; p_mutual_groups; p_mutual_fn_names } = view in
  [ (* The whole module record; in the view its functions have no bodies. *)
    "view.module", marshal p_module;
    "view.target", marshal p_target;
    "view.scalars", marshal (p_emit_main, p_hot_reload, p_cap_manifest, p_type_decls);
    "view.hr_names", marshal (T.Hot_reload.Name_table.names p_hr_names);
    (* Empty in the view. *)
    "view.impl_hashes", tbl p_impl_hashes;
    "view.hr_sig_hashes", tbl p_hr_sig_hashes;
    "view.caps", marshal (p_cap_attrib, p_cap_decls);
    (* Which functions are in a mutual-TCO group, and with which others.  A
       group's bodies are in the key of the unit that emits it. *)
    "view.mutual_groups",
    marshal (List.map (List.map (fun (f : T.Tir.fn_def) -> f.T.Tir.fn_name)) p_mutual_groups,
             p_mutual_fn_names) ]
  @ ctx_parts p_facts

(** Process state emission reads that is not in the view: what the passes
    before it leave in module-level tables, and the switches the driver
    sets.  Every module-level table or switch of a module the emitter calls
    into is here, traced ([Provenance]), or listed in
    [scripts/emit-state.list] with the reason emission does not read it;
    [scripts/check-emit-state.sh] (CI: doc-lint) fails when the emitter gains
    state, or names a value of another module, that the list does not have. *)
let process_parts () : (string * string) list =
  [ "clo_flags", tbl T.Clo_flags.table;
    (* [Unwind.table], the releases of each call, is keyed by the call node:
       [unwind_of] finds a unit's entries by walking its own bodies, and
       checks the count against [Unwind.recorded]. *)
    "unwind",
    marshal (!T.Unwind.active, !T.Unwind.supported, sorted T.Unwind.fns_with_pads,
             Lazy.force T.Unwind.mode);
    "lower_state.module_init_fns", tbl T.Lower_state._module_init_fns;
    (* [Lower_state._saved_iface_methods]. *)
    "lower_state.iface_methods", tbl (T.Lower_state.get_iface_methods ());
    "lower_state.html_render_native", marshal !T.Lower_state.html_render_native;
    "lower_types.record_type_params", tbl T.Lower_types.record_type_params;
    "lower_types.type_params", tbl T.Lower_types.type_params;
    "mono.stdlib_impl_syms", tbl T.Mono.stdlib_impl_syms;
    "hot_reload",
    marshal (sorted T.Hot_reload.stdlib_actor_fns, sorted T.Hot_reload.user_actor_fns,
             sorted T.Hot_reload.entry_file_fns, sorted T.Hot_reload.work_entry_fns);
    "migrate_msg_pins",
    marshal (sorted T.Migrate_msg_pins.pins, sorted T.Migrate_msg_pins.pinned_names,
             sorted T.Migrate_msg_pins.by_fn, !T.Migrate_msg_pins.pending);
    "dispatch_registry", tbl T.Dispatch_registry.table;
    "collision_set.frozen", marshal (Option.map sorted !T.Collision_set.frozen);
    "handler_owner", tbl T.Handler_owner.tbl;
    "borrow", marshal (sorted T.Borrow._scalar_only, sorted T.Borrow._variant_decls);
    "perceus_core.fn_ret_tys", tbl T.Perceus_core.fn_ret_tys;
    (* [Provenance.module_file] is traced ([Provenance.entry_file]). *)
    "provenance.current_host", marshal !T.Provenance.current_host;
    "switches",
    marshal (!T.Tir_names.fn_local_counters, !T.Llvm_builtins.rc_checks,
             !T.Llvm_toplevel.pin_main, !T.Llvm_toplevel.c_exports, !T.Llvm_toplevel.debug_info,
             !T.Pass_switch.disabled, Lazy.force T.Llvm_rc_inline.env_disabled,
             !T.Unwind.library, T.Unwind.cas_tag ()) ]

let program_parts (view : T.Llvm_prepass.t) : (string * string) list =
  view_parts view @ process_parts ()

let digest_parts (parts : (string * string) list) : string =
  let b = Buffer.create 4096 in
  List.iter (fun (name, v) ->
      Object_store.add_field b name;
      Object_store.add_field b (Blake3.hash_string v)) parts;
  Blake3.hash_string (Buffer.contents b)

(* Every expression of [e], outermost first, left to right, into nested
   function definitions too. *)
let rec iter_exprs (f : T.Tir.expr -> unit) (e : T.Tir.expr) : unit =
  f e;
  match e with
  | T.Tir.ELet (_, a, b) | T.Tir.ESeq (a, b) -> iter_exprs f a; iter_exprs f b
  | T.Tir.ELetRec (fns, b) ->
    List.iter (fun (fd : T.Tir.fn_def) -> iter_exprs f fd.T.Tir.fn_body) fns;
    iter_exprs f b
  | T.Tir.ECase (_, brs, def) ->
    List.iter (fun (br : T.Tir.branch) -> iter_exprs f br.T.Tir.br_body) brs;
    Option.iter (iter_exprs f) def
  | T.Tir.EAtom _ | T.Tir.EApp _ | T.Tir.ECallPtr _ | T.Tir.ETuple _ | T.Tir.ERecord _
  | T.Tir.EField _ | T.Tir.EUpdate _ | T.Tir.EAlloc _ | T.Tir.EStackAlloc _ | T.Tir.EFree _
  | T.Tir.EIncRC _ | T.Tir.EDecRC _ | T.Tir.EAtomicIncRC _ | T.Tir.EAtomicDecRC _
  | T.Tir.EReuse _ | T.Tir.EAllocHole _ | T.Tir.ESetField _ -> ()

(** What the unwind planner recorded for the calls of [fn], in the order a
    walk of the body meets them.  [None] when the walk does not find as many
    entries as the planner recorded for [fn] (no key then). *)
let unwind_of (fn : T.Tir.fn_def) : string option =
  if not !T.Unwind.active then Some ""
  else begin
    let found = ref [] and n = ref 0 and at = ref 0 in
    iter_exprs (fun e ->
        (match T.Unwind.releases e with
         | Some ops -> incr n; found := (!at, ops) :: !found
         | None -> ());
        incr at)
      fn.T.Tir.fn_body;
    if !n = T.Unwind.recorded_for fn.T.Tir.fn_name then Some (marshal (List.rev !found))
    else None
  end

(** The digest of a unit's own functions: [fns] and the mutual-TCO groups
    it emits.  [None]: no key for this unit. *)
let own_digest ~(fns : T.Tir.fn_def list) ~(groups : T.Tir.fn_def list list) : string option =
  let b = Buffer.create 4096 in
  let ok = ref true in
  let add (fn : T.Tir.fn_def) =
    Object_store.add_field b (Blake3.hash_string (marshal fn));
    match unwind_of fn with
    | Some u -> Object_store.add_field b (Blake3.hash_string u)
    | None -> ok := false in
  List.iter add fns;
  Object_store.add_field b "groups";
  List.iter (fun g ->
      Object_store.add_field b (string_of_int (List.length g));
      List.iter add g) groups;
  if !ok then Some (Blake3.hash_string (Buffer.contents b)) else None

(** Test hook, never set by a build that reuses anything: leave one input
    out of the key ([MARCH_EMIT_SKIP_WEAKEN], read by the driver, which then
    neither reads nor writes records).  It exists so the test that no two IR
    texts share a key can be shown to fail on a key with a hole. *)
type weaken = No_own | No_program | No_unit_number

let weaken_of_string = function
  | "own" -> Some No_own | "program" -> Some No_program | "unit" -> Some No_unit_number
  | _ -> None

(* The last program hashed, for [changed_since_make]. *)
let last : (T.Llvm_prepass.t * (string * string) list) option ref = ref None

(** The hashed inputs of the last {!make} that are different now.  Emission
    must leave every one alone: a unit's key is computed before any unit is
    emitted, and a table emission wrote to would be an input whose value
    depends on what was emitted first.  [MARCH_EMIT_SKIP_DEBUG] prints it
    after emission; [test/test_emit_skip.ml] requires it empty. *)
let changed_since_make () : string list =
  match !last with
  | None -> []
  | Some (view, before) ->
    let h = List.map (fun (n, v) -> (n, Blake3.hash_string v)) in
    List.filter_map (fun ((n, a), (_, b)) -> if String.equal a b then None else Some n)
      (List.combine before (h (program_parts view)))

(** [make ~extra view] hashes the program once and returns the key of a
    unit.  [extra]: the driver's identity and switches.  [None] from the
    result: the unit has no key and is emitted.  An exception while hashing
    (a value that cannot be marshalled) is no key for any unit. *)
let make ?(weaken : weaken option) ~(extra : string) (view : T.Llvm_prepass.t)
  : k:int -> want_fn_table:bool -> fns:T.Tir.fn_def list -> groups:T.Tir.fn_def list list
    -> string option =
  match
    let parts = program_parts view in
    if Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None then
      last := Some (view, List.map (fun (n, v) -> (n, Blake3.hash_string v)) parts);
    (match Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" with
     | Some path when path <> "" && path <> "1" ->
       (* One line per hashed input, to compare two builds with `diff`. *)
       let oc = open_out path in
       List.iter (fun (n, v) -> Printf.fprintf oc "%s %s\n" n (Blake3.hash_string v)) parts;
       close_out oc;
       (* And the two largest inputs in words: every type, and every
          function's signature, one per line (`<file>.types`, `<file>.fns`). *)
       let m = view.T.Llvm_prepass.p_module in
       let oc = open_out (path ^ ".types") in
       List.iter (fun td -> output_string oc (T.Pp.string_of_type_def td); output_char oc '\n')
         m.T.Tir.tm_types;
       close_out oc;
       let oc = open_out (path ^ ".fns") in
       List.iter (fun (fd : T.Tir.fn_def) ->
           Printf.fprintf oc "%s(%s) : %s\n" fd.T.Tir.fn_name
             (String.concat ", " (List.map T.Pp.string_of_var fd.T.Tir.fn_params))
             (T.Pp.string_of_ty fd.T.Tir.fn_ret_ty)) m.T.Tir.tm_fns;
       close_out oc
     | _ -> ());
    digest_parts parts
  with
  | exception e ->
    if Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None then
      Printf.eprintf "[emit-skip] no pre-emit keys: %s\n%!" (Printexc.to_string e);
    fun ~k:_ ~want_fn_table:_ ~fns:_ ~groups:_ -> None
  | program ->
    fun ~k ~want_fn_table ~fns ~groups ->
      match own_digest ~fns ~groups with
      | exception e ->
        if Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None then
          Printf.eprintf "[emit-skip] unit %d has no key: %s\n%!" k (Printexc.to_string e);
        None
      | None ->
        if Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None then
          Printf.eprintf "[emit-skip] unit %d has no key: unwind entries not all found\n%!" k;
        None
      | Some own ->
        let b = Buffer.create 512 in
        Object_store.add_field b "march-unit-pre-v1";
        Object_store.add_field b extra;
        Object_store.add_field b (if weaken = Some No_program then "" else program);
        Object_store.add_field b (if weaken = Some No_unit_number then "" else string_of_int k);
        Object_store.add_field b (string_of_bool want_fn_table);
        Object_store.add_field b (if weaken = Some No_own then "" else own);
        if Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None then
          Printf.eprintf "[emit-skip] unit %d: extra %s program %s own %s\n%!" k
            (String.sub (Blake3.hash_string extra) 0 12) (String.sub program 0 12)
            (String.sub own 0 12);
        Some (Blake3.hash_string (Buffer.contents b))

let () = T.Emit_trace.hash := Blake3.hash_string
