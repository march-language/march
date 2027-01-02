(** Program emission, part 1 of 3: the whole-program prepass.

    {!Llvm_emit.emit_module} is {!prepass}, then {!Llvm_unit.emit_unit} once,
    then {!Llvm_shared.emit_shared} (specs/plans/precompiled-stdlib-plan.md,
    S2).  With one unit the text is byte for byte what the single function
    emitted.  Like its siblings, this file uses no [open]. *)

(** What emission needs to know about the whole program, computed before the
    first function body is emitted and not written afterwards. *)
type t = {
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
  (* The fact tables, held in an emitter context whose accumulators are never
     used: constructor info, the kind table, top-level function signatures,
     externs, native-vector parameters, hot-reload names and hashes.  A unit
     emits through [Llvm_ctx.unit_ctx p_facts]. *)
  p_facts : Llvm_ctx.ctx;
  (* The `%T = type { … }` lines of the unboxed aggregates, which every
     module that mentions them must declare. *)
  p_type_decls : string;
  p_mutual_groups : Tir.fn_def list list;
  p_mutual_fn_names : string list;
}

let prepass
    ?(fast_math=false) ?(pmap_threshold=1024) ?(target=Llvm_toplevel.Native)
    ?(hot_reload=None) ?(impl_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(remote_impl_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(remote_sig_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(hr_sig_hashes=(Hashtbl.create 0 : (string, string) Hashtbl.t))
    ?(emit_main=true)
    ?(cap_attrib=([] : (string * string) list))
    ?(cap_decls=([] : (string * string) list))
    ?(cap_manifest : string option)
    ?(k_table : Kind.table option)
    (m : Tir.tir_module) : t =
  (* type defs are threaded via ctx.type_defs (set below); reset the
     repr-consistency audit per module emission. *)
  Hashtbl.reset Llvm_ctx._repr_audit;
  (* Check 4 reads the recorded decisions back after emission. *)
  Llvm_ctx.repr_audit_forced := Tir_verify.enabled ();
  Llvm_toplevel.dbg_reset ();
  (* Capability markers: start each module emission with a clean slate so
     symbols recorded by a previous emission in the same process (tests,
     forge multi-entry checks) cannot leak into this module's markers. *)
  Llvm_builtins.reset_called_syms ();
  (* Hot Code Reload: intern the names of every reloadable (boundary) function
     into NAME_IDs for the dispatch table.
     Actor dispatch functions (e.g. Counter_dispatch) have no module prefix in
     TIR because lower.ml strips the top-level file-module name from all
     declarations (only nested submodule functions retain their prefix).
     We include every APP actor's *_dispatch function so that actor hot-reload
     works when the --hot-reload boundary is the file-level module.  A stdlib
     actor's is never a slot (owner decision 2026-09-30): a stdlib change is a
     toolchain change, deployed by restart, and a deploy must not pause or
     migrate the actor answering SWIM pings.  Decided by loader provenance,
     see [Hot_reload.is_slot_actor_dispatch]. *)
  (* The entry file's own top-level fns are bare-named too, and are slots
     when the prefix names the entry module (2026-10-01, see
     [Hot_reload.is_entry_file_slot]).  Program entries (`main`, `<Mod>.main`)
     never are: the running root frame must not be swapped
     ([Hot_reload.is_program_entry]).  All of it is [Hot_reload.is_slot_fn],
     the one predicate the driver's slot-hash fold uses too. *)
  let hr_names =
    match hot_reload with
    | None -> Hot_reload.Name_table.build []
    | Some cfg ->
      m.Tir.tm_fns
      |> List.filter_map (fun fn ->
           let n = fn.Tir.fn_name in
           if Hot_reload.is_slot_fn cfg n then Some n else None)
      |> Hot_reload.Name_table.build
  in
  let k_table = match k_table with Some t -> t | None -> Kind.of_module m in
  let ctx = Llvm_ctx.make_ctx ~fast_math ~pmap_threshold ~hot_reload ~hr_names
      ~wasm32:(Llvm_toplevel.is_wasm32 target)
      ~type_defs:m.Tir.tm_types ~k_table () in
  (* Patch .so: hide all non-exported symbols so intra-.so PLT calls prefer the
     .so's own definitions over same-named symbols in the server binary.  This
     is the compile-time complement to RTLD_DEEPBIND (which is Linux-only). *)
  let ctx = { ctx with Llvm_ctx.compile_so = not emit_main; hr_sig_hashes } in
  (* Distributed OTP L4: populate CAS hash maps for remote_ref_hashes constant folding. *)
  Hashtbl.iter (Hashtbl.replace ctx.Llvm_ctx.remote_impl_hashes) remote_impl_hashes;
  Hashtbl.iter (Hashtbl.replace ctx.Llvm_ctx.remote_sig_hashes)  remote_sig_hashes;
  ctx.Llvm_ctx.native_rt <- not (Llvm_toplevel.is_wasm_target target);
  Llvm_toplevel.build_ctor_info ctx m;
  (* A browser module is downloaded, so it carries record shapes only when
     something reads them. *)
  ctx.Llvm_ctx.shape_meta <-
    ctx.Llvm_ctx.native_rt || Llvm_emit_data.needs_record_shapes ctx m;
  (* Register user-defined extern functions *)
  Llvm_toplevel.register_externs ctx m.Tir.tm_externs;
  List.iter (fun fn ->
      Hashtbl.replace ctx.Llvm_ctx.top_fns fn.Tir.fn_name true;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_ret_ty fn.Tir.fn_name fn.Tir.fn_ret_ty;
      Hashtbl.replace ctx.Llvm_ctx.top_fn_nparams fn.Tir.fn_name (List.length fn.Tir.fn_params);
      Hashtbl.replace ctx.Llvm_ctx.top_fn_param_tys fn.Tir.fn_name
        (List.map (fun (v : Tir.var) -> v.Tir.v_ty) fn.Tir.fn_params);
      if fn.Tir.fn_params = [] then
        Hashtbl.replace ctx.Llvm_ctx.zero_arg_fns fn.Tir.fn_name true;
      (* Populate unqualified_fns: maps the unqualified suffix (e.g.
         "base64_encode") to the fully qualified name ("Crypto.base64_encode").
         Used to fix up cross-module ECallPtr calls where lower.ml left the
         function name unqualified.  First registration wins to avoid
         collisions between modules sharing an unqualified name.
         NOTE: we do NOT add the unqualified name to top_fns — that would
         shadow local variables with the same name (e.g. a boolean variable
         named "abs" would incorrectly resolve to @Math.abs).

         EXCLUDE interface-impl-mangled names ("Iface$Type.method", e.g.
         "Show$List.show" or a further-specialized "Show$List.show$List_Int")
         from this map (Wave 2 Task 1 — defense in depth for the
         println-of-list miscompile).  mono.ml now propagates the
         substitution when it enqueues a resolved impl, so a nested
         `show(x)` call inside `impl Show(List(a)) when Show(a)` should
         ALWAYS be resolved to the concrete impl (e.g. Show$Int.show) by
         mono before reaching llvm_emit.  If mono ever regresses and leaves
         a bare interface-method call unresolved again, this map must NOT
         silently rebind it to an arbitrary same-named impl (that was the
         actual bug — a bare `show` got hijacked to `Show$List.show`,
         the LIST impl applied to a raw element).  Detected by checking for
         a '$' before the LAST '.' — ordinary qualified names ("Crypto.
         base64_encode", "App.Core.b") never contain '$', so they are
         unaffected.

         EXCLUDE a builtin's name too: a bare one is the builtin.  Lowering
         has qualified every call that means a module's own fn of that name,
         so the map gave the stdlib's `string_reverse(s)` to a library's
         `fn string_reverse`. *)
      (match String.rindex_opt fn.Tir.fn_name '.' with
       | Some i ->
         if not (Tir_names.is_iface_mangled fn.Tir.fn_name) then begin
           let unq = String.sub fn.Tir.fn_name (i+1)
                       (String.length fn.Tir.fn_name - i - 1) in
           if not (Hashtbl.mem ctx.Llvm_ctx.unqualified_fns unq || Builtin_table.is_builtin unq) then begin
             Hashtbl.replace ctx.Llvm_ctx.unqualified_fns unq fn.Tir.fn_name
           end
         end
       | None -> ()))
    m.Tir.tm_fns;
  (* Identify mutual-TCO groups.  Functions in these groups are emitted as
     combined dispatch functions + thin wrappers — they must NOT also be
     emitted individually via emit_fn. *)
  let mutual_groups = Llvm_tco.find_mutual_tco_groups ctx m.Tir.tm_fns in
  let mutual_fn_names =
    List.concat_map (fun g -> List.map (fun fn -> fn.Tir.fn_name) g)
      mutual_groups
  in
  (* Native-vector TCO slot PRE-PASS (must run before ANY function body is
     emitted, including the mutual-TCO groups below, because a caller may be
     emitted before its callee).  Publishes [native_vec_param_idxs] — the SAME
     function [emit_fn] calls to build the slot, so the two cannot drift — to
     call sites via [ctx.native_vec_params].  Members of a mutual-TCO group are
     deliberately EXCLUDED: they are emitted by
     [Llvm_tco.emit_mutual_tco_group], which has no native vector slot arm, so
     their vector params stay `ptr` and may escape into a heap aggregate that
     then owns the box — a call site must NOT release those. *)
  List.iter (fun fn ->
      if List.mem fn.Tir.fn_name mutual_fn_names then ()
      else
        match Llvm_toplevel.native_vec_param_idxs fn with
        | [] -> ()
        | idxs -> Hashtbl.replace ctx.Llvm_ctx.native_vec_params fn.Tir.fn_name idxs)
    m.Tir.tm_fns;
  { p_module = m; p_target = target; p_emit_main = emit_main;
    p_hot_reload = hot_reload; p_hr_names = hr_names;
    p_impl_hashes = impl_hashes; p_hr_sig_hashes = hr_sig_hashes;
    p_cap_attrib = cap_attrib; p_cap_decls = cap_decls;
    p_cap_manifest = cap_manifest;
    p_facts = ctx;
    p_type_decls = Buffer.contents ctx.Llvm_ctx.preamble;
    p_mutual_groups = mutual_groups; p_mutual_fn_names = mutual_fn_names }


let unit_view (p : t) : t =
  let m = p.p_module in
  let stub (fn : Tir.fn_def) = { fn with Tir.fn_body = Tir.ETuple [] } in
  { p with
    p_module = { m with Tir.tm_fns = List.map stub m.Tir.tm_fns };
    p_impl_hashes = Hashtbl.create 0 }
