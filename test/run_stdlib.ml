(* Stdlib suites plus the compiled HTTP server's end-to-end suite.  The
   latter lives in its own module (test_http_native.ml) but rides this
   runner deliberately: run_stdlib.exe is executed by `dune runtest`, so
   CI's `test` job runs it on both macOS and Linux.  See the header of
   test/test_http_native.ml for why that wiring is the whole point.

   run_groups, so CI's macOS job can run the groups in MARCH_TEST_PROCS
   processes: one process took 19-24 min there and was the job's last suite
   to finish (December 2026).  Two groups are ~70% of the time
   (adversarial-regressions and the compiled HTTPS server, ~280 s each on a
   4-core Linux box), so they start first.  Unset, it is Alcotest.run. *)
let () =
  Test_helpers.run_groups "march-stdlib"
    ~first:[ "adversarial-regressions"; "https server (compiled, end-to-end)";
             "http server (compiled, end-to-end)" ]
    (Test_stdlib_suite.stdlib_suites @ Test_http_native.suites @ Test_https_native.suites
     @ Test_socket_timeout.suites @ Test_tls_groups.suites @ Test_tls_sigpipe.suites)
