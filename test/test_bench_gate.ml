(** Bench gate: every program in [bench/] must compile, run, exit 0, and print
    its known answer.

    WHY THIS EXISTS. Nothing in the test suite compiled or ran [bench/*.march].
    The benchmarks were only ever exercised by hand, by someone deliberately
    measuring performance. That gap hid real, severe breakage for weeks at a
    time:

      - Perceus FBIP in-place reuse was disabled program-wide. tree_transform
        ran 7.5x slower than its published figure — slower than OCaml on the
        one workload FBIP exists to win — and nothing went red.
      - iolist_template and string_pipeline crashed outright (SIGBUS, exit
        138) on a non-tail IOList walk overflowing the green-thread stack.
      - deque_ops never terminated: a lazily-loaded stdlib module left
        Deque.pop_front unspecialized, so a boxed Some was decoded as a niche
        Option(Int) and no popped value ever matched.

    Every one of those is a plain "compile it and look at the output" failure.
    This gate is deliberately cheap and dumb: it does not measure time, so it
    cannot be flaky on a loaded machine, and it makes no performance claim. It
    answers one question — does the program still produce the right answer? —
    which is exactly the question that went unasked.

    (Performance regressions are a separate problem; see bench/RESULTS.md.
    A wall-clock gate would be flaky on shared CI, so this is not one.)

    WHAT IS AND ISN'T COVERED. Every bench/*.march is in exactly one bucket
    below, and the buckets are exhaustive by construction: [test_manifest_is_
    exhaustive] enumerates the directory and fails if any file is in neither
    list. A new benchmark therefore cannot be silently ungated — the cost of
    adding one is one line here, and the failure mode if you forget is a red
    test naming your file, not silence. That property is the whole point: the
    bugs above survived because absence of coverage is invisible.

    TIMING-BEARING OUTPUT. Four benches print wall-clock lines ("time: 2 ms").
    Their computed values are perfectly deterministic — only the timings move
    — so rather than drop the coverage they are compared with timings masked
    (see [strip_timings]). Their checksums are still fully checked. *)

let bench_dir () =
  (* test_helpers resolves the compiler exe; the bench dir sits beside it in
     the source tree. Prefer an explicit override so the gate is runnable from
     anywhere (dune sandbox, a worktree, CI). *)
  match Sys.getenv_opt "MARCH_BENCH_DIR" with
  | Some d -> d
  | None ->
    let candidates = ["bench"; "../bench"; "../../bench"] in
    (match List.find_opt Sys.file_exists candidates with
     | Some d -> d
     | None -> "bench")

(* How a bench's stdout is compared. *)
type compare_mode =
  | Exact          (** byte-identical stdout *)
  | IgnoreTiming   (** identical after masking "<n>ms" / "<n> ms" *)

(* Mask wall-clock numbers so a timing-bearing bench is still value-checked.
   Replaces the DIGITS before an ms suffix, leaving surrounding text intact,
   so a change in what is printed still fails — only the number is free.

   KNOWN LIMITATION, deliberately not fixed: this matches digits BEFORE `ms`,
   so it does not normalise `ms=326` (json_stream), `TIME_MS 10.118`
   (the simd family) or a `us` suffix. That is survivable because every
   timing-bearing bench is pinned by `timing_value_anchors` instead, which is
   the stronger check — after the anchors run, this function's only remaining
   job is the non-empty guard. Widening the pattern to eat more digit shapes
   would risk masking a legitimate value for no benefit; if you ever need it
   widened, add the anchors first and see whether you still do.
   See specs/progress/2026-09-16-bench-gate-manifest-and-ci.md. *)
let strip_timings (s : string) : string =
  Str.global_replace (Str.regexp "[0-9]+\\( *\\)ms") "<T>\\1ms" s

(* name, expected stdout (trimmed), comparison mode.

   CAPTURE these, never write them from memory. Two entries here were first
   filled in by hand from a truncated view of the output and were simply
   wrong (invented tree counts, an ackermann line the program does not
   print); the gate caught both on its first run, which is the system working
   — but the cheap path is to run the program and paste what it prints. Where
   a bench's own header states its answer (iolist_template -> 2092654,
   string_pipeline -> 644449, deque_ops -> 20001000000) the captured value was
   cross-checked against it. *)
let gated : (string * string * compare_mode) list = [
  (* ── sort family: all compute the same checksum over the same input ──
     This family crashed compiled for weeks (the sort RC-underflow family);
     the shared 1423 checksum is the anchor that would have caught it. *)
  "alphadev_sort",      "1423", Exact;
  "heapsort",           "1423", Exact;
  "insertion_sort",     "1423", Exact;
  "introsort",          "1423", Exact;
  "mergesort",          "1423", Exact;
  "sort_small_batched", "1423", Exact;
  "timsort",            "1423", Exact;
  "sort_nearly_sorted", "0\n0", Exact;

  (* ── core compute / codegen ── *)
  "fib",              "102334155",    Exact;
  "list_ops",         "333333666666", Exact;
  (* ocap phase 1 per-operation cost benches: deterministic counts. *)
  "clock_loop",       "10000000",     Exact;
  "spawn_loop",       "299995",       Exact;
  (* ocap phase 4 run-time authority benches: 1M checks inside a scoped
     frame under a scoped launch (every one passes), and list_ops with
     capturing function values in a program with a frame. *)
  "cap_check_slow",   "1000000",      Exact;
  "cap_capture_closures", "333333666666\n333333666666", Exact;
  (* ocap phase 5 restrict-entry benches: 1M entries of a literal scoped
     restrict (framed), a scope-free one (frame dropped) and a computed one
     over a Scope value; each sums n + 1 over the loop. *)
  "restrict_enter",          "500000500000", Exact;
  "restrict_enter_static",   "500000500000", Exact;
  "restrict_enter_computed", "500000500000", Exact;
  (* ocap phase 6 dependency-grant benches: 1M app -> dep boundary calls,
     each doing 1,000 internal dep calls of n + 1, under a scoped grant
     (framed) and an unscoped proven grant (frame dropped). Both need a
     library path and a grants file: see [bench_envs]. *)
  "grant_enter",        "500000500000000", Exact;
  "grant_enter_static", "500000500000000", Exact;
  (* checked Int `+ - *` in counted loops: the cost the 2026-10-30
     overflow trap adds per iteration. *)
  "index_loop",       "548550000003", Exact;
  (* Int `/` and `%`: a literal, a gcd and a loop-invariant divisor; the
     zero-divisor check moved inline on 2026-11-06. *)
  "int_divmod",       "640000000 8933305 135136885134996", Exact;
  (* an unboxed P2(Int, Int) built in the arms of an `if`, 50M times: the
     struct-typed case join slot (specs/progress/2026-09-30-unbox-aware-case-
     join-slot.md). *)
  "branch_aggregate", "1249999975000000", Exact;
  (* list_ops with its helpers in a nested module, for the hot-reload
     boundary-cost measurement (#587). Same program, same answer. *)
  "list_ops_nested",  "333333666666", Exact;
  "merkle",           "6400",         Exact;
  "string_build",     "2888895",      Exact;
  "mutual_recursion",
  "even/odd result: true\n\
   state_machine result: 1\n\
   collatz steps from 27: 111", Exact;

  (* ── the three that were silently broken (see header) ── *)
  "tree_transform",  "104857600",   Exact;  (* FBIP showcase *)
  (* 30M shared releases of a 48-field record, then its one final drop. *)
  "wide_record_shared_drop", "450000225000000\n42", Exact;
  "iolist_template", "2092654",     Exact;  (* was SIGBUS *)
  "string_pipeline", "644449",      Exact;  (* was SIGBUS *)
  "deque_ops",       "20001000000", Exact;  (* was a non-terminating drain loop *)

  (* ── allocation / GC ── *)
  "binary_trees",
  "stretch tree of depth 16 check: 131071\n\
   32768 trees of depth 4 check: 1015808\n\
   8192 trees of depth 6 check: 1040384\n\
   2048 trees of depth 8 check: 1046528\n\
   512 trees of depth 10 check: 1048064\n\
   128 trees of depth 12 check: 1048448\n\
   32 trees of depth 14 check: 1048544\n\
   long lived tree of depth 15 check: 65535", Exact;

  (* ── concurrency: fork-join and parallel collections ──
     par_fib is the canary for the task_await missed-wakeup deadlock (fixed
     2026-07-25); these check the ANSWER, never the timing, so they are not
     scheduler-order sensitive even though the schedule itself varies. *)
  "par_fib",       "102334155", Exact;
  "par_worksteal", "102334155", Exact;
  "par_map",       "849666",    Exact;
  "parallel",      "16777216",  Exact;
  (* Two actors exchange 1,000,000 messages (#587). The count is the number of
     handled messages, and wait_done loops until all have landed, so it does
     not depend on how the scheduler interleaves them. *)
  "actor_ping",    "1000000",   Exact;
  (* 10,000 typed Actor.calls, each declined with Actor.abandon; the last line
     is the open-call table's size after them (Scheduler.stat(12)), which must
     be 0 (plan 2026-12-17 typed Actor.call, Task 15). *)
  "actor_call_abandon_storm", "abandoned 10000 of 10000\nopen calls left: 0", Exact;

  (* ── pure checksums: one stable line, no timing ──
     Captured 2026-09-16 by compiling each with --opt 2 and running it twice,
     which is also how they were shown to be run-to-run stable. Every one of
     these had been sitting outside the manifest since it was added. *)
  "list_producers",     "239988000",         Exact;
  "string_case",        "checksum=200000000", Exact;
  "string_scan",        "checksum=135000150", Exact;
  "string_slice_walk",  "checksum=27000000",  Exact;
  "string_small_churn", "checksum=17793810",  Exact;
  "string_split_large", "checksum=39000000",  Exact;
  "string_split_fold",  "fold_split checksum=39000000\nfold_split_ranges checksum=39000000", Exact;

  (* ── timing-bearing: values checked, wall-clock masked ──
     IgnoreTiming does NOT compare `expected` at all: it requires every anchor
     in [timing_value_anchors] to appear in the output. An entry here with no
     anchors therefore checks only that the program printed SOMETHING, which
     is how array_numeric and dataframe_bench sat here for months with no
     value coverage at all. [test_ignore_timing_entries_have_anchors] now
     makes that combination a failure rather than a silent hole. *)
  "array_numeric",       "", IgnoreTiming;
  "dataframe_bench",     "", IgnoreTiming;
  "hash_map_bench",      "", IgnoreTiming;
  "rrb_bench",           "", IgnoreTiming;
  "json_stream",         "", IgnoreTiming;
  "ring_buf",            "", IgnoreTiming;
  "json_stream_strings", "", IgnoreTiming;
  "scratch_string_memmem", "", IgnoreTiming;
  "simd_f32",            "", IgnoreTiming;
  "simd_kernels",        "", IgnoreTiming;
  "simd_map",            "", IgnoreTiming;
  "simd_map2",           "", IgnoreTiming;
  "simd_sum",            "", IgnoreTiming;
  (* NativeArray chains, unfused vs hand-fused, and the fold inline loop
     (specs/plans/2026-09-30-nativearray-fold-inline-loop.md); Float vs Int
     through closures (specs/plans/2026-09-30-float-closure-unboxing.md). Both
     print `TIME <case> <variant> <ms>` lines and one CHECKSUM. *)
  "native_array_chains", "", IgnoreTiming;
  "float_closure_calls", "", IgnoreTiming;
  "steady_state_ring",   "", IgnoreTiming;
  "string_parallel_scan", "", IgnoreTiming;
  (* vector_math prints one FRACTIONAL float and no timing at all. It is here
     rather than in the Exact block on purpose: x86 and arm may contract a
     multiply-add differently, which moves the last digits, so pinning the
     whole literal invites a cross-platform flake that reproduces nowhere.
     The anchor keeps the leading digits, which is what a real regression
     would move. *)
  "vector_math",         "", IgnoreTiming;
  (* frame throughput over a loopback cluster connection (sealed frames since
     distributed-deploys step 11a); ephemeral port, so safe to run here. *)
  "cluster_frames",      "", IgnoreTiming;
  (* the remote actor-message path (encode, sealed frame, read, decode,
     Node.payload), the old List(Int) way and the Bytes way, over a loopback
     cluster connection; ephemeral port. *)
  "node_send_frames",    "", IgnoreTiming;
  (* datagram rate through stdlib Udp over loopback, ephemeral ports. The
     lockstep counts are exact; the flood lines are all measurement. *)
  "udp_flood",           "", IgnoreTiming;
]

(* Benches deliberately NOT gated, each with the reason. These bind fixed TCP
   ports, so running them in a test suite is unsafe on a shared machine and
   meaningless in a sandbox: a stale port-holder from an unrelated session
   already produced one misdiagnosis in this repo ("bind failed" /
   "malformed hello" from a 34-hour-old zombie holding port 29850). *)
let excluded : (string * string) list = [
  ("println_loop",
   "prints 1_000_000 lines by design (a console-throughput bench for ocap phase 1); \
    its last line is the count, but pinning a megabyte of stdout adds nothing");
  (* Not "cannot run in CI" like the rest of this list, but "gating it here
     would add nothing": every value array_sort prints is either a wall-clock
     microsecond count (free to vary) or a `first=` element that
     test/native/native_arr_sort.march already pins against List.sort_by at 13
     sizes and 8 input patterns. It also spends several seconds in List.sort_by
     at n = 1e6 by design, which is a poor fit for a gate. Its timings are
     recorded in specs/benchmarks.md. Note that IgnoreTiming could not mask it
     as-is anyway: strip_timings masks digits before `ms`, and this bench
     reports `us`. *)
  "array_sort",         "timing benchmark; values pinned by test/native/native_arr_sort.march";
  "compile_time_probe", "compile-time input for scripts/compile-time-bench.sh, not a runtime benchmark: the script rewrites its BENCH: lines per run";
  "http_get",           "network client: connects to an external HTTP server";
  "http_get_close",     "network client: connects to an external HTTP server";
  "http_get_keepalive", "network client: connects to an external HTTP server";
  "island_perf_server", "server: binds a fixed port and serves until killed";
]

(* The timing-bearing benches have no pinned literal (their output is long and
   mostly timings); they are pinned by a stable VALUE substring instead, so a
   wrong checksum still fails. *)
let timing_value_anchors : (string * string list) list = [
  "hash_map_bench", ["check=14999850000"];
  "cluster_frames", ["payload 64 B: received 5000 frames, 320000 bytes";
                     "payload 1024 B: received 2000 frames, 2048000 bytes";
                     "payload 16384 B: received 300 frames, 4915200 bytes"];
  "node_send_frames", ["list 64 B: received 5000 messages, 320000 bytes";
                       "list 1024 B: received 2000 messages, 2048000 bytes";
                       "list 16384 B: received 300 messages, 4915200 bytes";
                       "bytes 64 B: received 5000 messages, 320000 bytes";
                       "bytes 1024 B: received 2000 messages, 2048000 bytes";
                       "bytes 16384 B: received 300 messages, 4915200 bytes"];
  "rrb_bench",      ["seq_sum=500000500000"; "par_sum=500000500000"];
  "udp_flood",      ["lockstep 64 B x64: received 64000 datagrams, 4096000 bytes";
                     "lockstep 1200 B x64: received 32000 datagrams, 38400000 bytes"];

  (* Added 2026-09-16, captured from a real run, never written from memory.
     Anchors are chosen to be the values a miscompile would move, and to
     EXCLUDE anything measured: no *_TIME_MS, no MIN_NS/MAX_NS, no latency
     BUCKET counts, no per-worker ms. Verified stable by diffing two runs:
     in every bench below, only the timing lines differed. *)
  "array_numeric",   ["result: 49500."; "checksum: 99000."; "result: 4999950000"];
  "dataframe_bench", ["Result rows: 490"; "Groups: 5"; "cat_4 | 200 | 51.5"];
  "json_stream",     ["checksum=280000"];
  "ring_buf",        ["checksum 50015349651157"];
  "json_stream_strings", ["stream_events=8000"; "parse_len=2000000"];
  "scratch_string_memmem", ["ABSENT_RESULT 0"; "LATE_RESULT 633600000"];
  "simd_f32",        ["SUM_RESULT 5000000."; "MAP_RESULT 15000000.";
                      "MAP2_RESULT 15000000."];
  (* DOT_COMPOSED and PARITY_CHECKSUM are fractional floats; anchored on the
     integer part only, for the contraction reason given at vector_math. *)
  "simd_kernels",    ["DOT_SIMD_RESULT 10000001."; "DOT_COMPOSED_RESULT 10000002.";
                      "SCAN_SIMD_RESULT 12345678"; "SCAN_SCALAR_RESULT 12345678"];
  "simd_map",        ["RESULT 9950000."];
  "simd_map2",       ["RESULT 9950000."];
  "simd_sum",        ["RESULT 2475000."];
  (* Captured 2026-10-01 from compiled runs. native_array_chains' checksum
     includes reassociated Float sums whose last digits may differ by vector
     width across architectures, so it is anchored on its leading digits only,
     for the reason given at vector_math. float_closure_calls sums integers
     held in Floats, which is exact, but is anchored the same way. *)
  "native_array_chains", ["CHECKSUM 1652742813"];
  "float_closure_calls", ["CHECKSUM 5597200000"];
  (* OPS/WORK are the configuration echoed back, CHECKSUM is the work actually
     done. MIN_NS happened to match across two runs and is still a measurement:
     not an anchor. *)
  "steady_state_ring", ["OPS 2000000"; "WORK 512"; "CHECKSUM 2147485486592511"];
  "string_parallel_scan", ["checksum=16000000"];
  (* Integer part only. The full value is 6853874.21103 here, but a
     multiply-add contracted on one target and not the other perturbs an
     integrator loop by more than the first decimal, so anchoring that digit
     would buy a cross-platform flake rather than coverage. A real miscompile
     moves this number grossly, not in the tenths. *)
  "vector_math",     ["6853874"];
]

(* ── Harness ─────────────────────────────────────────────────────────── *)

let trim s = String.trim s

let read_file_opt path =
  try
    let ic = open_in_bin path in
    Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
      Some (really_input_string ic (in_channel_length ic)))
  with Sys_error _ -> None

(* Benches that drive the stdlib's @[stdlib_internal] cluster plumbing
   (NetKernel, PeerReader, ClusterConn) over raw descriptors, so they compile
   as stdlib sources (ocap phase 2, task 9). *)
let stdlib_source_benches = [ "cluster_frames"; "node_send_frames" ]

(* Benches that compile against a dependency on MARCH_LIB_PATH under a
   dependency grant (ocap phase 6). Each entry names the dependency's
   directory under bench/ (copied beside the bench's temp dir, as the source
   is copied into it), its package name and the grant's scope text. A grants
   file's library root must be absolute, so it is written per run, into the
   temp dir, naming the copy's real path. Every other bench gets no environment
   and no extra flag, exactly as before. *)
let bench_envs : (string * (string * string * string)) list = [
  "grant_enter",        ("grant_enter_dep", "grant_dep", "IO.FileRead(\"/srv/\")");
  "grant_enter_static", ("grant_enter_dep", "grant_dep", "IO.FileRead");
]

(* Copy bench/<dep_dir>/*.march into [tmp].deps/<dep_dir> and write
   [tmp]/dep-grants granting it. Returns the env prefix and the extra
   compiler flag. The copy sits beside [tmp], not in it: a granted library
   root inside the entry's own source directory is [dep_module_conflict]
   (its modules would also load as the app's). *)
let bench_env ~tmp (dep_dir, pkg, scope) : string * string =
  let src_dir = Filename.concat (bench_dir ()) dep_dir in
  let deps = tmp ^ ".deps" in
  Unix.mkdir deps 0o755;
  let dst_dir = Filename.concat deps dep_dir in
  Unix.mkdir dst_dir 0o755;
  Array.iter (fun f ->
    if Filename.check_suffix f ".march" then
      match read_file_opt (Filename.concat src_dir f) with
      | None -> ()
      | Some data ->
        let oc = open_out_bin (Filename.concat dst_dir f) in
        output_string oc data; close_out oc)
    (Sys.readdir src_dir);
  let root = Unix.realpath dst_dir in
  let grants = Filename.concat tmp "dep-grants" in
  let oc = open_out_bin grants in
  Printf.fprintf oc "%s\t%s\tforge.toml:1\t%s\n" pkg root scope;
  close_out oc;
  (Printf.sprintf "MARCH_LIB_PATH=%s " (Filename.quote root),
   Printf.sprintf " --dep-grants %s" (Filename.quote grants))

let compile_and_run (name : string) : (string, string) result =
  let main_exe = Test_helpers.find_main_exe () in
  let src = Filename.concat (bench_dir ()) (name ^ ".march") in
  if not (Sys.file_exists src) then Error (Printf.sprintf "missing source %s" src)
  else begin
    let tmp = Filename.temp_file ("march_bench_" ^ name) "" in
    Sys.remove tmp;
    Unix.mkdir tmp 0o755;
    let bin = Filename.concat tmp name in
    (* Compile from a COPY in the temp dir, never from bench/ itself.
       `march --compile` writes its intermediate <source>.ll beside the
       SOURCE, so compiling in place both litters the tree (bench/*.ll is
       gitignored, which is how it went unnoticed) and hard-fails with
       "Permission denied" wherever the source dir is read-only — e.g. inside
       dune's sandbox, which is exactly where this gate runs in CI. *)
    let src_copy = Filename.concat tmp (name ^ ".march") in
    (match read_file_opt src with
     | None -> ()
     | Some data ->
       let oc = open_out_bin src_copy in
       output_string oc data; close_out oc);
    let src = src_copy in
    let (cmd_prefix, env_args) =
      match List.assoc_opt name bench_envs with
      | Some e -> bench_env ~tmp e
      | None -> ("", "") in
    match Test_helpers.compile_march_or_skip ~cmd_prefix
            ~extra_args:((if List.mem name stdlib_source_benches
                          then "--opt 2 --stdlib-source" else "--opt 2")
                         ^ env_args)
            ~main_exe ~bin ~src () with
    | None -> Error "SKIP:no-clang"
    | Some bin ->
      let out_file = Filename.concat tmp "out.txt" in
      (* Hard-bounded: a hung bench must never take the suite with it. The
         task_await deadlock did exactly that to CI for ~2 days. *)
      (match Test_helpers.run_with_timeout ~timeout_secs:180.0
               ~stdout_file:out_file [| bin |] with
       | `Timeout ->
         Error (Printf.sprintf
                  "%s did not terminate within 180s (compiled). A bench that \
                   hangs is a real regression — deque_ops hung exactly this \
                   way on a boxed-vs-niche decode bug." name)
       | `Exited 0 ->
         (match read_file_opt out_file with
          | Some s -> Ok (trim s)
          | None -> Error "could not read program output")
       | `Exited rc ->
         Error (Printf.sprintf
                  "%s exited %d (compiled). 138/139 = SIGBUS/SIGSEGV — \
                   iolist_template and string_pipeline both crashed this way \
                   on a stack-overflowing non-tail walk." name rc))
  end

let check_bench (name, expected, mode) () =
  match compile_and_run name with
  | Error "SKIP:no-clang" ->
    (* Tool absence is a legitimate, counted skip — not a silent pass. *)
    Printf.printf "  [skip] %s: clang unavailable\n%!" name
  | Error msg -> Alcotest.fail msg
  | Ok actual ->
    (match mode with
     | Exact ->
       Alcotest.(check string)
         (Printf.sprintf "%s stdout" name) expected actual
     | IgnoreTiming ->
       (* Value anchors must appear; timings are free. *)
       let anchors =
         Option.value ~default:[] (List.assoc_opt name timing_value_anchors) in
       List.iter (fun a ->
         let found =
           try ignore (Str.search_forward (Str.regexp_string a) actual 0); true
           with Not_found -> false in
         Alcotest.(check bool)
           (Printf.sprintf "%s output contains %s" name a) true found) anchors;
       (* And the program must have produced SOMETHING beyond whitespace —
          guards against an empty-output regression slipping past a mask. *)
       Alcotest.(check bool)
         (Printf.sprintf "%s produced output" name) true
         (String.length (strip_timings actual) > 0))

(** Every bench/*.march must be in exactly one bucket. This is what stops the
    gate from rotting: adding a benchmark without gating it fails HERE, by
    name, instead of silently reducing coverage. *)
let test_manifest_is_exhaustive () =
  let dir = bench_dir () in
  let on_disk =
    Sys.readdir dir
    |> Array.to_list
    |> List.filter (fun f -> Filename.check_suffix f ".march")
    |> List.map (fun f -> Filename.remove_extension f)
    |> List.sort String.compare
  in
  let known =
    List.map (fun (n, _, _) -> n) gated @ List.map fst excluded in
  let ungated = List.filter (fun n -> not (List.mem n known)) on_disk in
  let stale = List.filter (fun n -> not (List.mem n on_disk)) known in
  Alcotest.(check (list string))
    "every bench/*.march is either gated or explicitly excluded (add it to \
     `gated` with its expected output, or to `excluded` with a reason)"
    [] ungated;
  Alcotest.(check (list string))
    "no manifest entry names a bench that no longer exists" [] stale

(** An IgnoreTiming entry with no anchors is very nearly no gate at all: the
    only surviving assertion is "printed something non-empty". That is not
    hypothetical — array_numeric and dataframe_bench were in exactly that
    state, gated in name only, until 2026-09-16. Making it a failure here is
    what stops the mode from being used as an escape hatch. *)
let test_ignore_timing_entries_have_anchors () =
  let missing =
    List.filter_map (fun (name, _, mode) ->
      match mode with
      | Exact -> None
      | IgnoreTiming ->
        (match List.assoc_opt name timing_value_anchors with
         | Some (_ :: _) -> None
         | _ -> Some name)) gated
    |> List.sort String.compare
  in
  Alcotest.(check (list string))
    "every IgnoreTiming bench has at least one value anchor (otherwise the \
     gate only checks that output is non-empty — add one to \
     `timing_value_anchors`, captured from a real run)"
    [] missing;
  (* And the reverse: an anchor list for a name that is not gated is dead
     weight that reads like coverage. *)
  let gated_names = List.map (fun (n, _, _) -> n) gated in
  let orphaned =
    List.filter (fun (n, _) -> not (List.mem n gated_names)) timing_value_anchors
    |> List.map fst |> List.sort String.compare
  in
  Alcotest.(check (list string))
    "no anchor list names a bench that is not gated" [] orphaned

(* ── Compile-time budget for small programs ────────────────────────────

   The compile-time TARGET (specs/benchmarks.md, "Compile time") is a time:
   a body-only edit to a small program rebuilds in under 1 s of CPU with the
   default dev build.  `scripts/compile-time-bench.sh --opt default --corpus
   small --check-target` measures it.  A time cannot gate CI (see the WHY at
   the top: shared runners, and this repo has seen load averages over 200), so
   this gate pins the two deterministic things that time is made of instead:

   1. The default build is the dev build.  A plain `march --compile` runs
      clang at -O0, and `--release` at -O2.  At -O2 clang alone was 2.45 s of
      a 3.8 s rebuild of dataframe_bench; at -O0 it was 0.74 s.
   2. How much LLVM IR a small program emits.  clang -O0 and the emitter both
      scale with it, and almost all of it is stdlib code the program reaches
      (dataframe_bench: 197 lines, 4.8 MB, 673 functions).  A change that
      makes a small program drag in more stdlib, or emit bigger bodies, shows
      up here as a number in review, not as a slower edit loop nobody sees.

   Budgets are the 2026-12-14 measurement plus 25% (function counts: at least
   +3).  The IR is the same size for macOS and Linux targets (only the triple
   differs, and the two triples are the same length).  A legitimate growth
   past a budget is fine: raise the number in the same PR and say why. *)

(* name, max `define`s, max .ll bytes   (measured: defines / bytes) *)
let compile_budgets = [
  ("fib",                13,  77_000);   (* 10 / 61_079 *)
  ("tree_transform",     18,  96_000);   (* 14 / 76_642 *)
  ("binary_trees",       20, 108_000);   (* 16 / 86_263 *)
  ("list_ops",           24, 114_000);   (* 19 / 90_725 *)
  ("compile_time_probe", 22, 119_000);   (* 17 / 95_125 *)
  ("json_stream",        64, 720_000);   (* 51 / 575_963 *)
]

(* A private copy of bench/<name>.march in a fresh temp dir (`--emit-llvm`
   and `--compile` write <source>.ll beside the source; see compile_and_run).
   [edit] rewrites the text first. *)
let copy_bench ?(edit = fun s -> s) name =
  let src = Filename.concat (bench_dir ()) (name ^ ".march") in
  match read_file_opt src with
  | None -> Alcotest.fail (Printf.sprintf "missing source %s" src)
  | Some data ->
    let tmp = Filename.temp_file ("march_budget_" ^ name) "" in
    Sys.remove tmp;
    Unix.mkdir tmp 0o755;
    let copy = Filename.concat tmp (name ^ ".march") in
    let oc = open_out_bin copy in
    output_string oc (edit data); close_out oc;
    (tmp, copy)

let count_defines ll =
  String.split_on_char '\n' ll
  |> List.filter (fun l -> String.length l >= 7 && String.sub l 0 7 = "define ")
  |> List.length

let check_ir_budget (name, max_defines, max_bytes) () =
  let main_exe = Test_helpers.find_main_exe () in
  let (tmp, copy) = copy_bench name in
  let q = Filename.quote in
  (* --emit-llvm always regenerates <source>.ll (no CAS shortcut), and it is
     byte-identical to the IR `--compile` hands clang (checked on all six
     programs, 2026-12-14). *)
  let (rc, out) = Test_helpers.run_capture
      (Printf.sprintf "cd %s && %s --emit-llvm %s" (q tmp) (q main_exe) (q copy)) in
  if rc <> 0 then
    Alcotest.fail (Printf.sprintf "%s: --emit-llvm failed (exit %d):\n%s" name rc out);
  let ll_path = Filename.concat tmp (name ^ ".ll") in
  match read_file_opt ll_path with
  | None -> Alcotest.fail (Printf.sprintf "%s: no %s after --emit-llvm" name ll_path)
  | Some ll ->
    let bytes = String.length ll and defines = count_defines ll in
    Printf.printf "  %s: %d functions (budget %d), %d bytes of IR (budget %d)\n%!"
      name defines max_defines bytes max_bytes;
    if defines > max_defines then
      Alcotest.fail (Printf.sprintf
        "%s emits %d LLVM functions, over its budget of %d. A small program \
         now compiles more code on every edit; see compile_budgets in \
         test/test_bench_gate.ml (raise it with a reason if the growth is \
         intended)." name defines max_defines);
    if bytes > max_bytes then
      Alcotest.fail (Printf.sprintf
        "%s emits %d bytes of LLVM IR, over its budget of %d. See \
         compile_budgets in test/test_bench_gate.ml." name bytes max_bytes)

(* The clang level of the program's own IR, from the link command the
   compiler echoes under MARCH_ECHO_CC. [fib] is given a literal no earlier
   run used, so the source-level CAS cannot answer for it and clang runs. *)
let clang_level_of ~flags =
  let main_exe = Test_helpers.find_main_exe () in
  let unique = 1_000_000 + Unix.getpid () * 97 + int_of_float (Unix.gettimeofday () *. 1000.) mod 100_000 in
  let edit s =
    let re = Str.regexp_string "fib(40)" in
    Str.global_replace re (Printf.sprintf "fib(%d)" unique) s in
  let (tmp, copy) = copy_bench ~edit "fib" in
  let q = Filename.quote in
  let (rc, out) = Test_helpers.run_capture
      (Printf.sprintf "cd %s && MARCH_ECHO_CC=1 %s --compile%s -o %s %s"
         (q tmp) (q main_exe) flags (q (Filename.concat tmp "fib")) (q copy)) in
  if rc <> 0 && not (Test_helpers.clang_available ()) then None
  else begin
    if rc <> 0 then
      Alcotest.fail (Printf.sprintf "fib --compile%s failed (exit %d):\n%s" flags rc out);
    let cmd_line =
      String.split_on_char '\n' out
      |> List.find_opt (fun l -> String.length l > 13 && String.sub l 0 13 = "MARCH_CC_CMD:") in
    match cmd_line with
    | None ->
      Alcotest.fail (Printf.sprintf
        "fib --compile%s printed no MARCH_CC_CMD line (served from cache?):\n%s" flags out)
    | Some l ->
      let has lvl = try ignore (Str.search_forward (Str.regexp (" -O" ^ lvl ^ " ")) l 0); true
        with Not_found -> false in
      Some (List.filter has [ "0"; "1"; "2"; "3" ])
  end

let test_default_build_is_dev () =
  match clang_level_of ~flags:"" with
  | None -> Printf.printf "  [skip] clang unavailable\n%!"
  | Some levels ->
    Alcotest.(check (list string))
      "a plain `march --compile` compiles the program at -O0 (the dev build)" [ "0" ] levels

let test_release_build_is_o2 () =
  match clang_level_of ~flags:" --release" with
  | None -> Printf.printf "  [skip] clang unavailable\n%!"
  | Some levels ->
    Alcotest.(check (list string))
      "`march --compile --release` compiles the program at -O2" [ "2" ] levels

(* An explicit --opt N is the level, with or without --release. *)
let test_explicit_opt_wins () =
  List.iter (fun (flags, want) ->
    match clang_level_of ~flags with
    | None -> Printf.printf "  [skip] clang unavailable\n%!"
    | Some levels ->
      Alcotest.(check (list string))
        (Printf.sprintf "`march --compile%s` compiles the program at -O%s" flags want)
        [ want ] levels)
    [ (" --opt 2", "2"); (" --opt 3", "3"); (" --release --opt 1", "1");
      (" --opt 0 --release", "0") ]

let () =
  let cases =
    List.map (fun ((name, _, _) as b) ->
      Alcotest.test_case name `Slow (check_bench b)) gated
  in
  Alcotest.run "march-bench-gate" [
    ("manifest", [
       Alcotest.test_case "every bench is gated or explicitly excluded" `Quick
         test_manifest_is_exhaustive;
       Alcotest.test_case "every IgnoreTiming bench has value anchors" `Quick
         test_ignore_timing_entries_have_anchors ]);
    ("bench-programs", cases);
    ("compile-budget",
     Alcotest.test_case "plain --compile is the -O0 dev build" `Slow test_default_build_is_dev
     :: Alcotest.test_case "--release is -O2" `Slow test_release_build_is_o2
     :: Alcotest.test_case "an explicit --opt N wins over --release and the default" `Slow
          test_explicit_opt_wins
     :: List.map (fun ((name, _, _) as b) ->
          Alcotest.test_case ("IR budget: " ^ name) `Slow (check_ir_budget b))
          compile_budgets);
  ]
