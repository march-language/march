(* Under MARCH_CI_SKIP_OS_INDEPENDENT=1 (CI's macOS job) only these groups run;
   the rest run on Linux only. See [Test_helpers.keep_os_sensitive].

   Kept because they exercise the platform: linking (link_deps, static_link),
   the capability sandbox (seatbelt on macOS), what ends up in a linked
   binary (cap_strip, cap_markers), the concurrent-compile race on the IR file
   (first seen as a macOS link error), hot reload and sessions (dlopen), the
   compiled lowering of builtins, program argv, and the proof child (fork with
   a large heap, signals, process groups).

   The rest is typechecking, capability rules, diagnostics and CAS/cache logic;
   where it compiles a program, it asserts on the compiler's answer, not the
   binary's. None of it failed on macOS alone in Oct 2026. *)
(* Test_helpers.run_groups: one process unless MARCH_TEST_PROCS=N, which CI's
   `compiler` shard sets to the runner's core count (the suite was one busy core
   of four for its whole run). Groups run in separate processes then, so a
   group must not depend on another's files, ports or cwd state.

   [~alone:["resolver"]]: its "large multi-file MARCH_LIB_PATH check" asserts
   a CPU-time bound (30 s; ~20 s on an idle 4-core box). Beside $(nproc) other
   groups on a 4-vCPU runner the same work measured 30.2 s and 31.0 s
   (2026-12-16), so it fails on contention, not on a regression. Alone it
   measures the code again. Under MARCH_CI_SKIP_OS_INDEPENDENT=1 (macOS)
   [keep_os_sensitive] drops the group, and [run_groups] refuses an [~alone]
   name it does not have, so it is only asked for when present. *)
let () =
  let suites =
    Test_helpers.keep_os_sensitive
      (Test_compiler.compiler_suites @ Test_ctxesc.tests @ Test_stdlib_only.tests
       @ Test_hcr_stdlib_actors.tests @ Test_check_cas_cap_strict.tests
       @ Test_dl_check.tests)
      ~groups:
        [ "link_deps"; "static_link"; "cap_sandbox_runtime"; "cap_sandbox_profile";
          "cap_strip"; "cap_markers"; "compile_ll_race"; "hcr_closure_codegen";
          "hcr stdlib actors"; "session_compile"; "builtin_compiled_lowering";
          "prog_argv"; "proof-overlap" ]
  in
  let alone = List.filter (fun g -> List.mem_assoc g suites) [ "resolver" ] in
  Test_helpers.run_groups "march-compiler" ~alone suites
