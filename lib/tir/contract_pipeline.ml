(** The post-Lower TIR pipeline shared by the compiler driver and the LSP.

    Extracted mechanically from bin/main.ml (2026-09-03) and proven
    IR-identical with scripts/ir-oracle.sh.  Driver-only concerns that used
    to be interleaved with the passes (the policy audit, capability
    attribution / --cap-strict, phase snapshots, timings) are hooks so the
    driver keeps its exact behaviour while the LSP can run the SAME pass
    sequence and report the verdict the build will produce.  Order matters
    — see specs/features/compiler-pipeline.md "Pass-order note". *)

type result = {
  pre_opt : Tir.tir_module;
  (** Snapshot taken right after Escape, before [Opt.run]. *)
  final : Tir.tir_module;
  (** After [Native_map_inline]; ready for [Llvm_emit]. *)
  vectorize_diags : March_errors.Errors.diagnostic list;
  contract_diags : March_errors.Errors.diagnostic list;
  (** @[no_alloc] verdicts over [final]. *)
  allocating : (string, Alloc_contract.reason) Hashtbl.t Lazy.t;
  (** The transitive allocating set over [final], by TIR fn name — for the
      LSP lens / quick fix and --report-contracts. *)
  retaining : (string, Alloc_contract.retain) Hashtbl.t Lazy.t;
  (** The @[no_alloc(transient)] counterpart: functions that hand an
      allocation to something outliving the call. *)
  k_table : Kind.table;
  (** The per-type table the passes reasoned against, rebound to [final]'s
      type list — hand it to the emitter (specs/2026-09-10-type-kinds-design.md). *)
  borrow_map : Borrow.borrow_map;
  (** The converged parameter modes Perceus placed RC against (with any
      owned clones' rows).  A hot-reload slot's ABI hash folds them in
      ([March_cas.Hash.hcr_sig_hash]). *)
}

let island_suffixes = ["render"; "update"; "init"]

(** Escape hatch: [MARCH_NO_UNBOX=1] classifies every type Boxed, restoring the
    pre-Milestone-3 representation for bisection.  Read once per process. *)
let unboxing_env_disabled : bool Lazy.t =
  lazy (match Sys.getenv_opt "MARCH_NO_UNBOX" with
      | Some ("1" | "true" | "yes") -> true
      | _ -> false)

(** Escape hatch: [MARCH_NO_HOF_SPEC=1] turns off [Hof_spec] (higher-order
    function specialization and unboxed known calls) for A/B runs and
    bisection.  Read once per process. *)
let hof_spec_env_disabled : bool Lazy.t =
  lazy (match Sys.getenv_opt "MARCH_NO_HOF_SPEC" with
      | Some ("1" | "true" | "yes") -> true
      | _ -> false)

(** Escape hatch: [MARCH_NO_NATIVEARR_FUSION=1] turns off the NativeArray
    map/map2/fold chain fusion ([Fusion.run_nativearr]) and the sum-map
    peephole ([Native_map_inline.run ~sum_map]) for A/B runs and
    bisection.  Read once per process; part of the CAS key (bin/main.ml). *)
let nativearr_fusion_env_disabled : bool Lazy.t =
  lazy (match Sys.getenv_opt "MARCH_NO_NATIVEARR_FUSION" with
      | Some ("1" | "true" | "yes") -> true
      | _ -> false)

(** Escape hatch: [MARCH_NO_OWNED_CALLS=1] turns off owned-call drop fusion
    (Perceus redirecting a borrowed call whose argument dies there to an owned
    clone of the callee) for A/B runs and bisection.  Read once per process;
    part of the CAS key (bin/main.ml). *)
let owned_calls_env_disabled : bool Lazy.t =
  lazy (match Sys.getenv_opt "MARCH_NO_OWNED_CALLS" with
      | Some ("1" | "true" | "yes") -> true
      | _ -> false)

let run ?(snap = fun _ _ -> ()) ?opt_snap ?(stamp = fun _ -> ())
    ?(after_fusion = fun _ -> ()) ?(before_perceus = fun ~k_table:_ _ -> ())
    ?(after_perceus = fun _ -> ())
    ?(before_opt = fun _ -> ()) ?(extra_roots = [])
    ?(wasm_island = false) ?(is_js = false) ?(hot_reload = None)
    ?iface_methods ?(decls = []) ?(stamp_metrics = false)
    ?(dce_fail_open = true)
    ~opt (tir : Tir.tir_module) : result =
  (* A6: with [stamp_metrics] (the driver passes it under --timings) each
     stamp also carries the module's Tir_metrics counts at that point. *)
  let stamp_tir name (m : Tir.tir_module) =
    if stamp_metrics then
      stamp (name ^ "  " ^ Tir_metrics.to_string (Tir_metrics.of_module m))
    else stamp name
  in
  (* Provenance completeness: after every pass, any top-level fn still
     without an origin gets one naming that pass (see lib/tir/provenance.ml).
     Hooked on [snap] because every pass already reports to it. *)
  (* TIR verifier (A1; lib/tir/tir_verify.ml): under --verify-tir /
     MARCH_VERIFY_TIR=1 every pass's output is checked as it is reported,
     and the input is checked first as "tir-lower" (the driver's own
     tir-lower snap is a dump hook, not part of this pipeline). *)
  let verify = Tir_verify.enabled () in
  (* The kind table and borrow map, from the point the pipeline computes them
     (after Defun, before Perceus): check 2 and check 3 read them. *)
  let verify_k = ref None and verify_borrow = ref None in
  let verify_stage name tir =
    if verify then
      Tir_verify.enforce ~stage:name ?iface_methods ?k_table:!verify_k
        ?borrow_map:!verify_borrow tir in
  verify_stage "tir-lower" tir;
  let snap name tir =
    Provenance.sweep ~pass:name tir; verify_stage name tir; snap name tir in
  let decls = Alloc_contract.resolve_names decls tir in
  (* TRMC eligibility analysis (gated on MARCH_TRMC_REPORT).  Must run here:
     by tir-perceus the stdlib's nested `go` helpers are closures invoked via
     ECallPtr, so self-recursion is no longer syntactically visible. *)
  Trmc.report tir;
  (* Annotated functions must survive DCE so their own (optimised) bodies
     can be judged even when every caller inlined them. *)
  let extra_roots =
    extra_roots
    @ List.filter_map (fun d ->
        match d.Alloc_contract.d_form with
        | Some (Alloc_contract.Hard | Alloc_contract.Warn
               | Alloc_contract.Transient) -> Some d.Alloc_contract.d_name
        | _ -> None) decls
  in
  let pp = Reuse_probe.pass in
  let tir = pp "trmc" @@ fun () -> Trmc.transform_module tir in
  snap "tir-trmc" tir;
  (* For WASM island targets, mark render/update/init as exported.
     Set exports BEFORE monomorphization so the functions get mono'd. *)
  let tir =
    if not wasm_island then tir
    else begin
      let exports = List.filter_map (fun (fn : Tir.fn_def) ->
          let n = fn.Tir.fn_name in
          if List.exists (fun suffix ->
              n = suffix ||
              (String.length n > String.length suffix + 1 &&
               String.sub n (String.length n - String.length suffix - 1)
                 (String.length suffix + 1) = ("." ^ suffix))
            ) island_suffixes
          then Some n else None
        ) tir.Tir.tm_fns in
      { tir with Tir.tm_exports = exports }
    end
  in
  (* Pre-mono prune: drop what the roots cannot reach before Mono, Fusion and
     Defun run on it (they used to process the whole prepended stdlib).  Same
     gate and roots as the early DCE below, which would drop these functions
     anyway; [Dce_pre_mono] adds the edges Mono mints by name, and Mono raises
     if it ever resolves a name in [pruned].
     specs/2026-11-24-stdlib-compile-floor-design.md. *)
  let tir, pruned =
    if not (opt && hot_reload = None && (not is_js) && Pass_switch.on "dce-pre-mono")
    then (tir, None)
    else begin
      let tir, removed =
        pp "dce-pre-mono" @@ fun () -> Dce_pre_mono.prune ?iface_methods ~extra_roots ~fail_open:dce_fail_open tir in
      stamp_tir "dce-pre-mono" tir;
      (tir, Some removed)
    end
  in
  let tir = pp "mono" @@ fun () -> Mono.monomorphize ?iface_methods ?pruned tir in
  (* Dev builds: the type variables Mono leaves behind get names that do not
     move with the type checker's counter ([Tvar_canon]), before any pass
     builds a table from the module's types. *)
  let tir = if !Tir_names.fn_local_counters then pp "tvar-canon" (fun () -> Tvar_canon.run tir) else tir in
  snap "tir-mono" tir;
  stamp_tir "mono" tir;
  (* After mono, update tm_exports to use monomorphized names *)
  let tir =
    if tir.Tir.tm_exports <> [] then begin
      let matches_suffix name suffix =
        let base = match String.index_opt name '$' with
          | Some i -> String.sub name 0 i
          | None -> name
        in
        base = suffix ||
        (String.length base > String.length suffix + 1 &&
         String.sub base (String.length base - String.length suffix - 1)
           (String.length suffix + 1) = ("." ^ suffix))
      in
      let exports = List.filter_map (fun (fn : Tir.fn_def) ->
          let n = fn.Tir.fn_name in
          if List.exists (matches_suffix n) island_suffixes
          then Some n else None
        ) tir.Tir.tm_fns in
      { tir with Tir.tm_exports = exports }
    end else tir
  in
  (* Pin __rpc_stub functions so the DCE pass keeps them (and their callees)
     alive.  Without this, private stubs never called from March code are
     dropped before the CAS hash and LLVM emit steps can see them. *)
  let tir =
    let stub_suffix = "__rpc_stub" in
    let slen = String.length stub_suffix in
    let stubs = List.filter_map (fun (fn : Tir.fn_def) ->
        let n = fn.Tir.fn_name in
        let nl = String.length n in
        if nl > slen && String.sub n (nl - slen) slen = stub_suffix
        then Some n else None
      ) tir.Tir.tm_fns in
    if stubs = [] then tir
    else { tir with Tir.tm_exports = tir.Tir.tm_exports @ stubs }
  in
  (* ~H destination-passing rendering (lib/tir/html_dps.ml): native only
     (Lower_state.html_render_native), after Mono so every type is concrete
     and before Defun so a List.map lambda is still visible as a letrec. *)
  let tir =
    if opt && (not is_js) && Pass_switch.on "html-dps" then pp "html-dps" (fun () -> Html_dps.run tir) else tir in
  snap "tir-html-dps" tir;
  let tir = if opt && Pass_switch.on "fusion" then pp "fusion" (fun () -> Fusion.run ~changed:(ref false) tir) else tir in
  (* NativeArray map/map2 chain fusion (body substitution).  Native/wasm only:
     JS has no NativeArray codegen, so there is nothing to win there. *)
  let tir =
    if opt && (not is_js) && not (Lazy.force nativearr_fusion_env_disabled)
       && Pass_switch.on "nativearr-fusion"
    then pp "nativearr-fusion" (fun () -> Fusion.run_nativearr tir) else tir in
  snap "tir-fusion" tir;
  stamp_tir "fusion" tir;
  after_fusion tir;
  let tir = pp "defun" @@ fun () -> Defun.defunctionalize tir in
  snap "tir-defun" tir;
  stamp_tir "defun" tir;
  (* Early DCE: drop what the entry points cannot reach before the passes
     below run on it.  Without it every program carries the whole prepended
     stdlib (~9,000 fns) through Perceus, Drop, Escape and the Opt loop, only
     for the DCE at the end to keep a few dozen; that was ~40% of a small
     program's compile.  Defun is [Dce]'s stated precondition.  The roots are
     the final DCE's plus the [extra_roots] and NoAlloc functions that block
     pins after Escape, and the targets of [remote_ref_hashes] (the driver
     hashes those from the pre-opt TIR although nothing calls them), so this
     keeps a superset of what that DCE keeps;
     [tm_exports] is restored because it is also an ABI fact other passes
     read.  Off for JS (it has its own reachability rules) and when the
     optimizer is off.

     Under hot reload (C3a, specs/plans/2026-12-21-compiler-speed-parallel-plan.md
     §4.1) it runs too, with every hot-reload slot function ([Hot_reload.is_slot_fn])
     added to the roots.  The driver reads [pre_opt] for the hot-reload
     tables (slot hashes, the .hcr_manifest, the callers scan), and a deploy
     compares a node with its --compile-so patch function by function, so the
     kept set must not depend on which of the two is being built: it is
     decided by the roots alone (entry points, exports, tests, the extra
     roots, the remote_ref targets and the slots), which the two builds of
     the same source share.  Rooting the slots keeps every slot, and what it
     reaches, in [pre_opt] as before, whether or not the entry reaches it.
     What is dropped is what neither an entry nor a slot can reach: the final
     DCE drops it anyway, and today it only cost Borrow, Perceus, Drop,
     Escape and the first optimiser round their time (Drop alone built
     4,850 drop functions for it on forgepm). *)
  let tir =
    if not (opt && (not is_js) && Pass_switch.on "dce-early")
    then tir
    else pp "dce-early" @@ fun () -> begin
      let wanted = Hashtbl.create 16 in
      List.iter (fun n -> Hashtbl.replace wanted n ())
        (extra_roots @ Dce.remote_ref_targets tir);
      let is_slot = match hot_reload with
        | Some cfg -> Hot_reload.is_slot_fn cfg
        | None -> fun _ -> false in
      let pins = List.filter_map (fun (fn : Tir.fn_def) ->
          let n = fn.Tir.fn_name in
          if Hashtbl.mem wanted n
             || Hashtbl.mem wanted (Tir_names.strip_specialization_suffix n)
             || Alloc_contract.has_noalloc_policy fn
             || is_slot n
          then Some n else None) tir.Tir.tm_fns in
      (* [dce_fail_open:false] for analysis: a program whose roots
         are all gone, e.g. a file whose only function is polymorphic and
         uncalled so Mono dropped it, reaches nothing.  Failing open there
         would carry the whole prepended stdlib through every pass below. *)
      let pruned = Dce.prune_unreachable ~fail_open:dce_fail_open
          { tir with Tir.tm_exports = tir.Tir.tm_exports @ pins } in
      { pruned with Tir.tm_exports = tir.Tir.tm_exports }
    end
  in
  (* The per-type table is decided here — after Mono (which instantiates
     generic variants) and Defun (which adds the closure structs), so the
     decision is made on the type list the remaining passes see, and BEFORE
     the first pass that consults it.  Borrow, Perceus, Drop, Escape and
     Alloc_contract all receive THIS table; [Kind.rebind] at the end of this
     function re-keys the same decision to the final type list for the
     emitter.  The JS backend gets a table with nothing unboxed. *)
  let k0 = pp "kind-table" @@ fun () ->
    let collision_set = Collision_set.compute tir.Tir.tm_types in
    Kind.build ~externs:tir.Tir.tm_externs
      ~unboxing:(not is_js && not (Lazy.force unboxing_env_disabled))
      ~collision_set tir.Tir.tm_types
  in
  verify_k := Some k0;
  (* Portable closures (specs/2026-10-07-portable-closures-design.md): a
     closure handed to a many-call parallel combinator must not capture a
     native resource handle.  Here, right after Defun and the table build,
     every closure is still an explicit [alloc $Clo_...] at its call site,
     before Hof_spec clones higher-order functions per lambda.  The JS backend
     has no threads. *)
  let portable_diags =
    if is_js then [] else pp "portable" (fun () -> Portable.check ~k_table:k0 ~decls tir) in
  (* Known-call pass: run before Perceus so apply functions are still pure
     and eligible for inlining in the subsequent Opt fixed-point loop.  See
     the [is_apply_fn] guard in [Perceus]'s EApp post_dec_vars for why the
     closure-apply ABI must not get a caller-side post-call EDecRC. *)
  (* Hof_spec.specialize: clone a higher-order function whose closure parameter
     is static, per known lambda, so the indirect calls inside it become the
     direct [EApp(apply, clo :: args)] form Known_call produces.  Off for JS,
     under hot reload (a clone bakes a lambda into another function's copy,
     which the HCR identity machinery does not track) and with
     MARCH_NO_HOF_SPEC=1. *)
  let hof_spec_on =
    opt && (not is_js) && hot_reload = None && not (Lazy.force hof_spec_env_disabled)
    && Pass_switch.on "hof-spec" in
  let tir = if hof_spec_on then pp "hof-spec" (fun () -> Hof_spec.specialize tir) else tir in
  snap "tir-hof-spec" tir;
  let tir = if opt && Pass_switch.on "known-call-pre" then pp "known-call-pre" (fun () -> Known_call.run ~changed:(ref false) tir) else tir in
  snap "tir-known-call" tir;
  (* Beta-ADT: reduce case-of-known-constructor before Perceus so that the
     EAlloc is DCE'd before RC insertion. *)
  let tir = if opt && Pass_switch.on "beta-adt-pre" then pp "beta-adt" (fun () -> Beta_adt.run ~changed:(ref false) tir) else tir in
  snap "tir-beta-adt-pre" tir;
  (* P1 Layer 1: alpha-merge let-floating on RC-free TIR.  Must run BEFORE
     Perceus so RC is inserted once for the hoisted binding. *)
  let tir = if opt && Pass_switch.on "join-points-pre" then pp "join-points-pre" (fun () -> Join_points.run_pre ~changed:(ref false) tir) else tir in
  snap "tir-join-points-pre" tir;
  (* Pre-Perceus simplify: folds that are only sound before RC insertion. *)
  let tir = if opt && Pass_switch.on "simplify-pre" then pp "simplify-pre" (fun () -> Simplify.run ~pre_perceus:true ~changed:(ref false) tir) else tir in
  snap "tir-simplify-pre" tir;
  before_perceus ~k_table:k0 tir;
  (* Computed ONCE here and shared: [Perceus] places its RC ops against this
     answer, and [Escape]'s promotion-through-a-borrowed-callee verdict has to
     be taken against the SAME one — re-deriving it after RC insertion could
     disagree.  See [Escape]'s module doc. *)
  let borrow_map = pp "borrow" @@ fun () -> Borrow.infer_module ~k_table:k0 tir in
  (* Owned-call drop fusion: a call whose dying argument sits at a borrowed
     position goes to an owned clone of the callee instead of being followed
     by a deep drop (see [Perceus_core.owned_calls]).  The map handed on is
     extended with each clone's modes, so Drop and Escape — and Escape's
     promotion-through-a-borrowed-callee verdict in particular — judge a
     clone's owned positions as owned.  Off for JS (GC'd runtime), under hot
     reload (a clone is a second copy of a body the HCR identity machinery
     does not track, as for Hof_spec), unoptimised, and with
     MARCH_NO_OWNED_CALLS=1. *)
  let owned_calls =
    opt && (not is_js) && hot_reload = None
    && not (Lazy.force owned_calls_env_disabled) in
  let tir, borrow_map = pp "perceus" @@ fun () -> Perceus.perceus_owned ~owned_calls ~k_table:k0 ~borrow_map
      ~heap_lambdas:(hot_reload <> None) tir in
  (* The verifier judges every later stage against the map that includes the
     owned clones' modes. *)
  verify_borrow := Some borrow_map;
  snap "tir-perceus" tir;
  stamp_tir "perceus" tir;
  (* --why-copies reads the RC Perceus just placed (lib/tir/copy_report.ml). *)
  after_perceus tir;
  (* Deep-drop synthesis (lib/tir/drop.ml).  Skipped for the JS target, whose
     runtime is GC'd and ignores RC ops entirely. *)
  let tir = if is_js then tir else pp "drop" (fun () -> Drop.run ~k_table:k0 ~borrow_map tir) in
  snap "tir-drop" tir;
  stamp_tir "drop" tir;
  let tir = pp "escape" @@ fun () -> Escape.escape_analysis ~k_table:k0 ~borrow_map tir in
  snap "tir-escape" tir;
  stamp_tir "escape" tir;
  let pre_opt = tir in
  pp "cap-attribution" (fun () -> before_opt pre_opt);
  (* Extra DCE roots, given by pre-Mono name: expand to every clone whose
     specialization-stripped name matches, then pin them via tm_exports so
     the DCE inside [Opt.run] cannot prune them.  A rooted function's BODY is
     optimised exactly as it would be otherwise; only reachability differs. *)
  (* A Tagged(_, NoAlloc) function is never CALLED — Tagged is a phantom type
     with no value constructor — so DCE would drop it before the check could
     judge it.  Root it like an annotated one. *)
  let extra_roots =
    extra_roots
    @ List.filter_map (fun (fn : Tir.fn_def) ->
        if Alloc_contract.has_noalloc_policy fn then Some fn.Tir.fn_name else None)
      tir.Tir.tm_fns
  in
  let tir =
    if extra_roots = [] then tir
    else begin
      let wanted = Hashtbl.create 16 in
      List.iter (fun n -> Hashtbl.replace wanted n ()) extra_roots;
      let roots = List.filter_map (fun (fn : Tir.fn_def) ->
          let n = fn.Tir.fn_name in
          if Hashtbl.mem wanted n
             || Hashtbl.mem wanted (Tir_names.strip_specialization_suffix n)
          then Some n else None) tir.Tir.tm_fns in
      if roots = [] then tir
      else { tir with Tir.tm_exports = tir.Tir.tm_exports @ roots }
    end
  in
  (* The driver records Opt's per-pass snapshots through a different observer
     than the top-level stages (phases only, never MARCH_DUMP_TXT); default to
     [snap] for callers that don't care. *)
  let opt_snap = match opt_snap with
    | Some f -> (fun name m -> verify_stage name m; f name m)
    | None -> snap in
  let tir = if opt && Pass_switch.on "opt" then Opt.run ~snap:opt_snap ~hot_reload tir else tir in
  (* Prune functions unreachable from the entry points BEFORE LLVM emit, even
     when the optimizer is disabled: a linkability requirement, not an
     optimization (see the comment at this call's original site). *)
  let tir = pp "dce-final" @@ fun () -> Dce.prune_unreachable tir in
  (* @[vectorize]/@[vectorize(warn)]: verify against the SAME pre-rewrite TIR
     shape Native_map_inline.run is about to consume.  [check]'s return value
     MUST be used going forward — it has every Vectorize_mark sentinel
     stripped back out. *)
  let (tir, vectorize_diags) =
    if is_js then (tir, [])
    else
      let ctx = March_errors.Errors.create () in
      let tir' = pp "vectorize-check" @@ fun () -> Vectorize_check.check ctx tir in
      (tir', March_errors.Errors.sorted ctx)
  in
  (* P10 Phase 2: inline non-capturing NativeArray.map closures.  Native/wasm
     only — Js_emit has no codegen arm for the synthetic call. *)
  let tir =
    if is_js then tir
    else pp "native-map-inline" (fun () -> Native_map_inline.run ~sum_map:(not (Lazy.force nativearr_fusion_env_disabled)) tir) in
  snap "tir-native-map-inline" tir;
  (* Hof_spec.redirect_unboxed: a direct call to a Float/Int-signature apply fn
     goes to a clone emitted with native double/i64 parameters, so nothing is
     boxed.  After Perceus on purpose: the clone copies an RC-annotated body. *)
  let tir = if hof_spec_on then pp "hof-unboxed" (fun () -> Hof_spec.redirect_unboxed tir) else tir in
  snap "tir-hof-unboxed" tir;
  (* When opt is disabled there are no per-pass snaps; still emit one overall. *)
  if not opt then snap "tir-opt" tir;
  stamp_tir "opt" tir;
  (* @[no_alloc]: the last pass before emission, on the exact TIR Llvm_emit
     will consume. *)
  (* Hand the emitter exactly this decision: the same unboxed set the passes
     reasoned against, re-keyed to the final type list ([Kind.rebind]). *)
  Provenance.sweep ~pass:"pipeline-end" tir;
  let k_table = Kind.rebind k0 tir.Tir.tm_types in
  (* Lazy: read only by [Alloc_contract.check] for a declared obligation or a
     NoAlloc-policy function, and by --report-contracts and the LSP's
     contract lens.  0.2-0.6 s per compile otherwise spent for nothing. *)
  let allocating = lazy (Alloc_contract.allocating_fns ~k_table ~decls tir) in
  let retaining = lazy (Alloc_contract.retaining_fns ~k_table ~decls tir) in
  let contract_diags =
    portable_diags @ Alloc_contract.check ~decls ~allocating ~retaining ~opt tir in
  stamp_tir "alloc-contract" tir;
  let tir = if is_js then tir else Unwind.plan ~k_table ~borrow_map tir in
  (* Its own stamp: without one this pass's time read as `cas-hash`, the next
     stamp, and a 2 s regression in it was looked for in the hashing. *)
  stamp "unwind";
  { pre_opt; final = tir; vectorize_diags; contract_diags; allocating; retaining; k_table;
    borrow_map }

(** Whether the program declares a type a [Tagged(_, P)] parameter can name
    as a policy [Alloc_contract.check] judges ([Policy_dce.policy_table]:
    [NoAlloc], or [Realtime], which implies it).  The stdlib declares neither,
    so a program with a policy-tagged function declares one itself. *)
let rec declares_policy_type (decls : March_ast.Ast.decl list) : bool =
  List.exists (function
      | March_ast.Ast.DType (_, n, _, _, _) | March_ast.Ast.DAlwaysLinearType (_, _, n, _, _, _) ->
        List.mem n.March_ast.Ast.txt [ "NoAlloc"; "Realtime" ]
      | March_ast.Ast.DMod (_, _, inner, _) -> declares_policy_type inner
      | _ -> false)
    decls

(** How many times [check_contracts] has lowered a program in this process:
    lets a test show that a program it gates out is never lowered. *)
let check_lowerings = ref 0

(** Whether [check_contracts] lowers [m] at all (its gate, exposed so a
    caller sharing one lowering between it and the capability pass knows,
    before either runs, whether the shared run must go past the pre-opt
    snapshot). *)
let check_contracts_needed ~(user_decls : Alloc_contract.decl_info list)
    ~(user_ast : March_ast.Ast.decl list) (m : March_ast.Ast.module_) : bool =
  List.exists Alloc_contract.is_obligation user_decls
  || (Portable.declares_resource m
      && (declares_policy_type m.March_ast.Ast.mod_decls
          || Portable.reaches_parallel ~program:m.March_ast.Ast.mod_decls ~user:user_ast))

(** One lowering and one pipeline run, shared by the check paths' two TIR
    consumers: [check_contracts] (the whole pipeline) and
    [Cap_static.check_program] (the lowered module, and the pre-opt snapshot
    its [before_opt] hook sees).  Each field is forced on demand and keeps a
    failure as [Error] so each consumer turns it into its own diagnostic
    ([no_alloc_unchecked] / [cap_unchecked]) exactly as when it lowered for
    itself. *)
type shared_check = {
  sc_m : March_ast.Ast.module_;
  sc_full : bool;
  (** Run past the pre-opt snapshot to the end (the contract pass will read
      the result).  When false the run stops at the snapshot. *)
  sc_lowered : (Tir.tir_module * (string, (string * string) list) Hashtbl.t, exn) Stdlib.result Lazy.t;
  sc_pre_opt : (Tir.tir_module, exn) Stdlib.result Lazy.t;
  sc_final : (result, exn) Stdlib.result Lazy.t;
}

exception Stop_at_pre_opt

(** [shared_check ?type_map ~opt ~full m]: [None] when the two passes would
    not run the same pipeline, so sharing would change what one of them sees.
    They lower [m] with the same type map and [opt] (the callers pass the
    same), with [test_mode] off and the native pipeline (the callers share
    only then); what differs is that the contract pass hands [run] the
    program's allocation obligations ([decls]), which root their functions
    against both DCEs that run before the snapshot.  So share only when
    there is no such root, which leaves the two [run]s identical up to the
    snapshot.

    [?stamp_tir label tir]: called with the lowered module ("check-lower")
    and the pre-opt snapshot ("check-pre-opt"); the driver turns these into
    --timings lines with the module's counts.

    [?lazy_bodies]: lower the stdlib's bodies on demand
    ([Lower.lower_module ~lazy_bodies]).  The caller passes it only where
    [run]'s pre-mono prune runs (opt, native, no hot reload), so both
    consumers read TIR taken after the prune has removed the unreached
    stubs.  Never with an obligation: that case does not share.

    [?library_root] is the capability ceiling's fallback root predicate.
    When only the ceiling needs TIR, use these roots for the demand walk
    and both prunes so a library check keeps the functions it will inspect. *)
let shared_check ?type_map ?lazy_bodies ?library_root ?(stamp_tir = fun _ _ -> ()) ~opt ~full
    (m : March_ast.Ast.module_) : shared_check option =
  let decls = Alloc_contract.collect m in
  if List.exists Alloc_contract.is_obligation decls then None
  else begin
    let library_root =
      if not full && opt && Pass_switch.on "dce-pre-mono" then library_root else None in
    let sc_lowered = lazy (
      try
        let tir = Lower.lower_module ?type_map ?lazy_bodies ?library_root m in
        stamp_tir "check-lower" tir;
        Ok (tir, Lower.get_iface_methods ())
      with (Out_of_memory | Stack_overflow) as e -> raise e | e -> Error e) in
    let pre_opt = ref None in
    let sc_final = lazy (
      match Lazy.force sc_lowered with
      | Error e -> Error e
      | Ok (tir, iface_methods) ->
        try
          let extra_roots = match library_root with
            | Some extra_root when Dce.root_names ~fail_open:false tir = [] ->
              Dce.root_names ~extra_root ~fail_open:false tir
            | _ -> [] in
          let before_opt t =
            pre_opt := Some t;
            stamp_tir "check-pre-opt" t;
            if not full then raise Stop_at_pre_opt in
          Ok (run ~iface_methods ~decls ~opt ~before_opt ~extra_roots
                ~dce_fail_open:(extra_roots = []) tir)
        with (Out_of_memory | Stack_overflow) as e -> raise e | e -> Error e) in
    let sc_pre_opt = lazy (
      match Lazy.force sc_final, !pre_opt with
      | _, Some t -> Ok t           (* a failure after the snapshot is not the cap pass's *)
      | Error e, None -> Error e
      | Ok _, None -> Error (Failure "pipeline returned without a pre-opt snapshot")) in
    Some { sc_m = m; sc_full = full; sc_lowered; sc_pre_opt; sc_final }
  end

(** The allocation contracts, judged without emitting anything: what `march
    --check` and `march check` run when the program carries an obligation
    (`cap no_alloc` or a function-level @[no_alloc] form).  Lowers [m] (the
    whole program, stdlib included, as the build lowers it) and runs the SAME
    pipeline the build runs, so the verdict is the build's — in particular
    with the optimiser on unless the caller passed --no-opt, or a constructor
    Perceus reuses in place would be rejected here and accepted compiled.

    [user_decls] are the obligations to report on.  When the program has
    none this costs nothing.

    Without an obligation the pipeline can still report two things, and it
    runs only when one of them is possible: a [Portable] violation (needs a
    native [resource] somewhere in the program AND code in [user_ast] that
    can reach a parallel combinator, see [Portable.reaches_parallel]) and a
    [Tagged(_, NoAlloc)] policy violation (needs a [NoAlloc] or [Realtime]
    type, see [declares_policy_type]).  A program that only depends on a
    library declaring a resource (depot's [resource Db]) and never runs code
    in parallel is not lowered here at all.

    When lowering or a pass raises (a construct the
    compiled backend does not support), each obligation gets a
    [no_alloc_unchecked] warning instead of a rejection: the check could not
    run, which is not evidence the contract is broken. *)
let check_contracts ?type_map ?shared ~opt ~(user_decls : Alloc_contract.decl_info list)
    ~(user_ast : March_ast.Ast.decl list)
    (m : March_ast.Ast.module_) : March_errors.Errors.diagnostic list =
  if not (check_contracts_needed ~user_decls ~user_ast m) then []
  else
    let shared = match shared with
      | Some sc when sc.sc_full && sc.sc_m == m -> Some sc
      | _ -> None in
    match
      (try
         incr check_lowerings;
         let pipe = match shared with
           | Some sc ->
             (match Lazy.force sc.sc_final with Ok pipe -> pipe | Error e -> raise e)
           | None ->
             let tir = Lower.lower_module ?type_map m in
             let iface_methods = Lower.get_iface_methods () in
             run ~iface_methods ~decls:(Alloc_contract.collect m) ~opt tir in
         Ok pipe.contract_diags
       with
       | (Out_of_memory | Stack_overflow) as e -> raise e
       | Failure msg -> Error msg
       (* A positioned lowering rejection: [Printexc.to_string] gives it as
          one "file:line:col: error: … [slug]" line (errors.ml's printer). *)
       | e -> Error (Printexc.to_string e))
    with
    | Ok diags -> diags
    | Error why ->
      (* Keep the reason to one line. *)
      let why = match String.index_opt why '\n' with
        | Some i -> String.sub why 0 i | None -> why in
      Alloc_contract.unchecked_warnings ~why user_decls
