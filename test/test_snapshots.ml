(** TIR golden-snapshot tests (Wave 2 Task 4 / W2.2).

    Nothing in the test suite previously pinned the SHAPE of the TIR itself:
    every lowering/monomorphization/defunctionalization/Perceus (RC-insertion)
    regression so far was only ever caught (or missed) indirectly, by a
    program's runtime behavior changing. This module dumps the TIR for a
    small, hand-picked corpus at two canonical pipeline stages —
    "post-lower" (immediately after [Lower.lower_module], before mono) and
    "post-perceus" (after [Lower] -> [Mono] -> [Defun] -> [Perceus], i.e.
    after RC insertion/FBIP-reuse) — and diffs the pretty-printed text
    against a committed `.expected` file per corpus program per stage.

    WORKFLOW:
      - Run normally: `./_build/default/test/run_snapshots.exe -e` (or via
        `dune runtest`) diffs every corpus program's current TIR dump against
        its committed `test/snapshots/{lower,perceus}/<name>.expected` file.
        A mismatch fails with a unified-diff-style readable report (expected
        vs actual, line by line) naming the corpus program and stage.
      - Regenerate deliberately after an intentional TIR-shape change:
        `UPDATE_SNAPSHOTS=1 ./_build/default/test/run_snapshots.exe -e`
        overwrites every `.expected` file with the current dump and the run
        itself passes (regeneration, not verification). Re-run WITHOUT the
        env var afterwards to confirm the new baseline is now green, and
        `git diff test/snapshots/` to review exactly what changed before
        committing — a snapshot diff IS the code review artifact for any
        lowering/Perceus/Defun change.
      - The printer is [March_tir.Pp] ([string_of_fn_def] / [string_of_type_def]),
        chosen over [Tir.show_*] (the compact S-expression form used for
        content-hash fingerprinting) specifically because these files are
        meant to be READ by a human reviewing a refactor diff, not just
        compared byte-for-byte.
      - Every corpus program's [tm_fns]/[tm_types] is FILTERED to just the
        program's own top-level definitions before printing: [Lower]
        unconditionally injects synthetic Eq/Ord/Show/Hash impls for
        Int/Float/String/Bool/Unit into every module's [tm_fns] (see
        lower.ml's "Pre-populate _iface_methods with standard interface
        builtins" block, ~line 1949), and 3 builtin ADTs (Option/Result/List)
        into [tm_types] (lower.ml's [builtin_type_defs]) — unfiltered, EVERY
        snapshot would carry the same ~16 lines of prelude noise ahead of
        the 1-3 lines actually being pinned. The filter excludes any fn name
        beginning with one of the 4 known prelude interface-impl prefixes
        ("Eq$", "Ord$", "Show$", "Hash$") and the 3 known builtin type names
        ("Option", "Result", "List") — everything else (including
        compiler-generated lambda/join-point/apply names like
        "$lam2$apply$0", which DO pin real lowering/defun shape) is kept.
      - Determinism: every name a pass mints is structural (B1,
        specs/plans/incremental-codegen-cas-plan.md §14): a lambda is
        [$lam<k>_<host>], its apply fn [<lam>$apply$<k>_<host>], a fused
        helper [$fused_mf_<host>_<k>], so a dump depends only on the program
        being lowered, never on what else this process lowered first.
        Lowering numbers a function's temporaries ($t<n>, $f<n>, …) per
        top-level function ([Lower_state.enter_fn_body]), and TRMC its
        $trmc<n> likewise, so a snapshot's function does not change when
        another function of its program does; [Perceus.perceus] still
        resets its $rc_<n> counter once per module.  Verified by the
        determinism canary below and the 3-run check at landing. *)

let update_mode = Sys.getenv_opt "UPDATE_SNAPSHOTS" = Some "1"

(* ── Corpus ─────────────────────────────────────────────────────────────
   Each entry is (snapshot_name, path to .march source under
   test/snapshots/src/, relative to the project root). Kept in this
   explicit list (rather than directory-scanned) so adding a corpus program
   is a deliberate two-step: write the .march file, then list it here —
   an accidental extra file in src/ does not silently start being snapshotted
   (or silently NOT being snapshotted) without a code change showing up in
   review. *)
let corpus = [
  "guard_match",                     "guard_match.march";
  "typed_call",                      "typed_call.march";
  "discarded_call_result",           "discarded_call_result.march";
  "float_arms",                      "float_arms.march";
  "tuple_atom_string_arms",          "tuple_atom_string_arms.march";
  "no_wildcard_panic",               "no_wildcard_panic.march";
  "closure_hof",                     "closure_hof.march";
  "mixed_owned_borrowed_args",       "mixed_owned_borrowed_args.march";
  "cross_branch_consumption",        "cross_branch_consumption.march";
  "borrowed_field_escape",           "borrowed_field_escape.march";
  "scrutinee_borrowed_conservatism", "scrutinee_borrowed_conservatism.march";
  "mutual_tco",                      "mutual_tco.march";
  "trmc_modulo_cons",                "trmc_modulo_cons.march";
  "trmc_computed_arg_nested",        "trmc_computed_arg_nested.march";
  "fbip_dead_binding_reuse",         "fbip_dead_binding_reuse.march";
  "record_update",                   "record_update.march";
  "self_tco_loop",                   "self_tco_loop.march";
  "array_read_tco_loop",             "array_read_tco_loop.march";
  "nested_generic_adt",              "nested_generic_adt.march";
  "nested_cons_ctor_heap",           "nested_cons_ctor_heap.march";
  "interp_string_operand_rc",        "interp_string_operand_rc.march";
  "unboxed_aggregate",               "unboxed_aggregate.march";
  "unboxed_aggregate_branch_join",   "unboxed_aggregate_branch_join.march";
  "borrowed_scrutinee_field_read",   "borrowed_scrutinee_field_read.march";
  "nested_record_field_capture",     "nested_record_field_capture.march";
  "tuple_param_borrowed_destruct",   "tuple_param_borrowed_destruct.march";
  "borrowed_projection_tail_call",   "borrowed_projection_tail_call.march";
  "record_field_tail_projection",    "record_field_tail_projection.march";
  "record_branch_field_result",      "record_branch_field_result.march";
  "record_branch_field_statement",   "record_branch_field_statement.march";
  "tuple_destructure_moved_fields",  "tuple_destructure_moved_fields.march";
  "nominal_record_actor_drops",      "nominal_record_actor_drops.march";
  "auth_frame",                      "auth_frame.march";
  "auth_capture",                    "auth_capture.march";
  "auth_restrict",                   "auth_restrict.march";
  "auth_tail_hop",                   "auth_tail_hop.march";
]

(* ── Path resolution ────────────────────────────────────────────────────
   Mirrors test_helpers.ml's find_main_exe/march_project_root pattern: works
   both under `dune runtest` (CWD = project root) and the direct-binary
   invocation `./_build/default/test/run_snapshots.exe` (CWD wherever the
   caller happens to be, per this project's agent-safe recipe). *)
let project_root () =
  let cwd_relative = "test/snapshots" in
  if Sys.file_exists cwd_relative && Sys.is_directory cwd_relative then "."
  else Test_helpers.march_project_root ()

let snapshots_dir () = Filename.concat (project_root ()) "test/snapshots"

let src_path name =
  Filename.concat (Filename.concat (snapshots_dir ()) "src") name

let expected_path stage name =
  Filename.concat (Filename.concat (snapshots_dir ()) stage) (name ^ ".expected")

let read_file path =
  let ic = open_in_bin path in
  let n = in_channel_length ic in
  let b = Bytes.create n in
  really_input ic b 0 n;
  close_in ic;
  Bytes.to_string b

let write_file path contents =
  let oc = open_out_bin path in
  output_string oc contents;
  close_out oc

(* ── Filtering: strip prelude/builtin noise, see module doc comment ──── *)

let prelude_iface_prefixes = ["Eq$"; "Ord$"; "Show$"; "Hash$"]
let builtin_type_names = ["Option"; "Result"; "List"]

let has_prefix p s =
  String.length s >= String.length p && String.sub s 0 (String.length p) = p

(* Authority's run-time policy (stdlib/authority.march, ocap phase 4) is
   linked into every program that performs a capability operation (println
   -> Authority.check -> check_layers ...); its ~100 helpers would bury the
   user code each snapshot pins, so they are filtered like the prelude
   impls.  Its own shape is pinned by its tests, not by this corpus. *)
let filtered_fn_prefixes = prelude_iface_prefixes @ [ "Authority." ]

let is_prelude_fn (fn : March_tir.Tir.fn_def) =
  List.exists (fun p -> has_prefix p fn.March_tir.Tir.fn_name) filtered_fn_prefixes

let is_builtin_type (td : March_tir.Tir.type_def) =
  match td with
  | March_tir.Tir.TDVariant (n, _) -> List.mem n builtin_type_names
  | March_tir.Tir.TDRecord (n, _) -> List.mem n builtin_type_names
  | March_tir.Tir.TDClosure (n, _) -> List.mem n builtin_type_names

let user_fns (m : March_tir.Tir.tir_module) =
  List.filter (fun f -> not (is_prelude_fn f)) m.March_tir.Tir.tm_fns

let user_types (m : March_tir.Tir.tir_module) =
  List.filter (fun t -> not (is_builtin_type t)) m.March_tir.Tir.tm_types

(* ── Rendering: pp.ml's readable printer, sorted by name for a stable,
   diffable layout independent of internal list-build order. ─────────── *)

let render_module (m : March_tir.Tir.tir_module) =
  let types = user_types m in
  let fns =
    List.sort (fun (a : March_tir.Tir.fn_def) b -> String.compare a.fn_name b.fn_name)
      (user_fns m)
  in
  let buf = Buffer.create 1024 in
  Buffer.add_string buf (Printf.sprintf "-- types (%d) --\n" (List.length types));
  List.iter (fun t -> Buffer.add_string buf (March_tir.Pp.string_of_type_def t); Buffer.add_char buf '\n')
    types;
  Buffer.add_string buf (Printf.sprintf "-- fns (%d) --\n" (List.length fns));
  List.iter (fun (f : March_tir.Tir.fn_def) ->
    Buffer.add_string buf (Printf.sprintf "## %s\n" f.March_tir.Tir.fn_name);
    Buffer.add_string buf (March_tir.Pp.string_of_fn_def f);
    Buffer.add_string buf "\n\n"
  ) fns;
  Buffer.contents buf

(* ── Pipeline entry points ──────────────────────────────────────────────
   Same entry points test_helpers.ml's lower_module_typed/mono_module use;
   post-perceus composes Lower -> Mono -> Defun -> Perceus, mirroring
   test_helpers.ml's own emit_session_ir chain (the accepted precedent for
   this minimal 4-pass sequence in test code) rather than bin/main.ml's full
   pipeline, which also threads the opt_enabled-gated Fusion/Known_call/
   Beta_adt/Join_points/Simplify passes — deliberately excluded here so the
   snapshot pins core lowering/RC/FBIP behavior independent of optimizer
   on/off state. *)

(* TIR verifier (A1, lib/tir/tir_verify.ml), always on here: this harness
   hand-rolls the pipeline instead of going through Contract_pipeline, so it
   explicitly shares Perceus's kind table and borrow map with the post-Perceus
   RC-balance check.  A finding fails the case. *)
let verified ?k_table ?borrow_map stage tir =
  (match March_tir.Tir_verify.check ?k_table ?borrow_map ~stage tir with
   | [] -> ()
   | findings -> failwith (March_tir.Tir_verify.render ~stage findings));
  tir

let verified_perceus ~k_table ~borrow_map tir =
  verified ~k_table ~borrow_map "tir-perceus" tir

let test_perceus_verifier_checks_rc_balance () =
  let open March_tir.Tir in
  let x = { v_name = "x"; v_ty = TString; v_lin = Unr } in
  let f =
    { fn_name = "double_drop";
      fn_params = [x];
      fn_ret_ty = TInt;
      fn_body = ESeq (EDecRC (AVar x),
                       ESeq (EDecRC (AVar x), EAtom (ALit (March_ast.Ast.LitInt 0))));
      fn_kind = FnNormal }
  in
  let tir =
    { tm_name = "SnapshotRc";
      tm_fns = [f];
      tm_types = [];
      tm_externs = [];
      tm_exports = [];
      tm_tests = [];
      tm_io_fns = [] }
  in
  let k_table = March_tir.Kind.of_module tir in
  match verified_perceus ~k_table ~borrow_map:March_tir.Borrow.empty tir with
  | _ -> Alcotest.fail "the Perceus snapshot verifier accepted a double release"
  | exception Failure message ->
    Alcotest.(check bool) "reports the RC over-release" true
      (Test_helpers.contains "rc-balance/over-release: `x`" message)

(* Lowering as every pipeline runs it: [Lower.lower_module], then the
   `restrict` frames of ocap phase 5 ([Auth_rt.restricts]), the
   run-time frames of ocap phase 4 ([Auth_rt.frames]) and the capture of
   authority by function values ([Auth_rt.captures]), which leave a module
   with nothing to frame physically unchanged. *)
let lower_framed src =
  let tir = Test_helpers.lower_module_typed src in
  let tir, restricts_kept =
    March_tir.Auth_rt.restricts tir ~sites:March_tir.Lower.restrict_sites in
  let tir, frames_kept = March_tir.Auth_rt.frames tir ~needs:March_tir.Lower.fn_needs_tbl in
  let tir, grants_kept = March_tir.Auth_rt.grants tir ~tbl:March_tir.Lower.fn_grant_tbl in
  March_tir.Auth_rt.captures tir ~has_frames:(frames_kept || restricts_kept || grants_kept)
    ~repl:false

let dump_post_lower src =
  render_module (verified "tir-lower" (lower_framed src))

let run_perceus tir =
  let k_table = March_tir.Kind.of_module tir in
  let borrow_map = March_tir.Borrow.infer_module ~k_table tir in
  tir
  |> March_tir.Perceus.perceus ~k_table ~borrow_map
  |> verified_perceus ~k_table ~borrow_map

(* TRMC runs post-lower / pre-mono, exactly as [Contract_pipeline] runs it,
   and it always runs — so these snapshots pin TRMC's emitted shape.  Before
   this was wired in, the harness skipped the pass entirely and TRMC's
   emitted shape had no golden coverage at all: flipping the default moved
   zero snapshot lines, which reads as "nothing changed" when it actually
   meant "nothing was looking". *)
let dump_post_perceus src =
  let tir = verified "tir-lower" (lower_framed src) in
  let tir = verified "tir-trmc" (March_tir.Trmc.transform_module tir) in
  let tir = verified "tir-mono" (March_tir.Mono.monomorphize tir) in
  let tir = verified "tir-defun" (March_tir.Defun.defunctionalize tir) in
  let tir = run_perceus tir in
  render_module tir

(* ── Diffing ────────────────────────────────────────────────────────────
   A minimal line-oriented "expected vs actual" report: not a true LCS
   diff, but for these small (<20-line source, correspondingly small TIR)
   corpus programs a line-by-line pairing is exactly as readable and much
   simpler than a full diff algorithm. *)

let readable_diff ~expected ~actual =
  let split s = String.split_on_char '\n' s in
  let exp_lines = Array.of_list (split expected) in
  let act_lines = Array.of_list (split actual) in
  let n = max (Array.length exp_lines) (Array.length act_lines) in
  let buf = Buffer.create 256 in
  for i = 0 to n - 1 do
    let e = if i < Array.length exp_lines then Some exp_lines.(i) else None in
    let a = if i < Array.length act_lines then Some act_lines.(i) else None in
    if e <> a then begin
      let show = function Some s -> s | None -> "<end of file>" in
      Buffer.add_string buf
        (Printf.sprintf "  line %d:\n    expected: %s\n    actual:   %s\n"
           (i + 1) (show e) (show a))
    end
  done;
  Buffer.contents buf

(* ── Test-case construction ─────────────────────────────────────────────
   One alcotest case per (corpus program, stage): a mismatch names exactly
   which program/stage regressed rather than failing an aggregate. In
   UPDATE_SNAPSHOTS=1 mode the same case regenerates the .expected file and
   always passes (Step 2's "second run green" requirement is then satisfied
   by re-running WITHOUT the env var). *)

let check_stage stage_dir_name dump_fn (name, src_file) () =
  let src = read_file (src_path src_file) in
  let actual = dump_fn src in
  let expected_file = expected_path stage_dir_name name in
  if update_mode then begin
    write_file expected_file actual
  end else begin
    if not (Sys.file_exists expected_file) then
      Alcotest.failf
        "snapshot missing: %s (run with UPDATE_SNAPSHOTS=1 to generate it)"
        expected_file
    else begin
      let expected = read_file expected_file in
      if expected <> actual then
        Alcotest.failf
          "TIR snapshot mismatch for %s (stage=%s):\n%s\n(regenerate with \
           UPDATE_SNAPSHOTS=1 if this change is intentional, then review \
           `git diff %s`)"
          name stage_dir_name (readable_diff ~expected ~actual) expected_file
    end
  end

let lower_cases =
  List.map (fun entry ->
    let (name, _) = entry in
    Alcotest.test_case (name ^ " (post-lower)") `Quick
      (check_stage "lower" dump_post_lower entry)
  ) corpus

let perceus_cases =
  List.map (fun entry ->
    let (name, _) = entry in
    Alcotest.test_case (name ^ " (post-perceus)") `Quick
      (check_stage "perceus" dump_post_perceus entry)
  ) corpus

(* ── A6: per-pass metrics, pinned ───────────────────────────────────────
   The Tir_metrics counts (functions, allocation sites, RC ops, reuse tokens,
   join points) after each stage of this harness's pipeline, for three
   programs chosen to exercise reuse (FBIP), TRMC and closures.  A change
   that moves a count shows up as a one-line diff at a named stage; regenerate
   with UPDATE_SNAPSHOTS=1 like the TIR snapshots. *)
let metrics_corpus = [
  "fbip_dead_binding_reuse", "fbip_dead_binding_reuse.march";
  "trmc_modulo_cons",        "trmc_modulo_cons.march";
  "closure_hof",             "closure_hof.march";
]

let dump_metrics src =
  let buf = Buffer.create 256 in
  let line stage tir =
    Buffer.add_string buf
      (Printf.sprintf "%-12s %s\n" stage
         (March_tir.Tir_metrics.to_string (March_tir.Tir_metrics.of_module tir)));
    tir
  in
  let tir = line "tir-lower" (Test_helpers.lower_module_typed src) in
  let tir = line "tir-trmc" (March_tir.Trmc.transform_module tir) in
  let tir = line "tir-mono" (March_tir.Mono.monomorphize tir) in
  let tir = line "tir-defun" (March_tir.Defun.defunctionalize tir) in
  ignore (line "tir-perceus" (run_perceus tir));
  Buffer.contents buf

let metrics_cases =
  List.map (fun entry ->
    let (name, _) = entry in
    Alcotest.test_case (name ^ " (metrics)") `Quick
      (check_stage "metrics" dump_metrics entry)
  ) metrics_corpus

(* ── A6: Opt reaches its fixed point ────────────────────────────────────
   Opt.run iterates its passes until one iteration changes nothing, capped at
   5 iterations.  Assert CONVERGENCE (the last iteration changed nothing), not
   idempotence: a second Opt.run is not expected to be a no-op, and Perceus is
   not idempotent at all.  Runs the whole Contract_pipeline with ~opt:true
   over the snapshot corpus, the same entry point the compiler uses. *)
let test_opt_converges () =
  List.iter (fun (name, src_file) ->
    let src = read_file (src_path src_file) in
      let tir = Test_helpers.lower_module_typed src in
    ignore (March_tir.Contract_pipeline.run ~opt:true tir);
    Alcotest.(check bool)
      (Printf.sprintf "%s: Opt converged (iterations: %d of 5)" name
         !March_tir.Opt.last_iterations)
      true !March_tir.Opt.last_converged
  ) corpus

(* ── Determinism canary ─────────────────────────────────────────────────
   Runs each stage TWICE in the same process (independent of alcotest's own
   ordering/repetition) and asserts byte-identical output — a fast in-
   process proxy for the Step-4 "run the whole suite 3x" determinism check,
   catching a counter-reset regression immediately rather than only via an
   external repeated-run diff. *)
let test_double_run_determinism () =
  List.iter (fun (name, src_file) ->
    let src = read_file (src_path src_file) in
    let l1 = dump_post_lower src and l2 = dump_post_lower src in
    Alcotest.(check bool) (name ^ " post-lower double-run stable") true (l1 = l2);
    let p1 = dump_post_perceus src and p2 = dump_post_perceus src in
    Alcotest.(check bool) (name ^ " post-perceus double-run stable") true (p1 = p2)
  ) corpus

let suites = [
  ("tir_snapshots_lower", lower_cases);
  ("tir_snapshots_perceus", perceus_cases);
  ("tir_metrics", metrics_cases);
  ("opt_convergence", [
     Alcotest.test_case "Opt.run reaches its fixed point on the snapshot corpus" `Quick
       test_opt_converges;
   ]);
  ("tir_snapshots_determinism", [
     Alcotest.test_case "dumps are stable across repeated in-process runs" `Quick
       test_double_run_determinism;
   ]);
  ("tir_snapshots_verify", [
     Alcotest.test_case "post-Perceus snapshots run RC balance verification" `Quick
       test_perceus_verifier_checks_rc_balance;
   ]);
]
