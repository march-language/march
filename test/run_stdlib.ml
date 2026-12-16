(* Stdlib suites plus the compiled HTTP server's end-to-end suite.  The
   latter lives in its own module (test_http_native.ml) but rides this
   runner deliberately: run_stdlib.exe is executed by `dune runtest`, so
   CI's `test` job runs it on both macOS and Linux.  See the header of
   test/test_http_native.ml for why that wiring is the whole point. *)

(* Timing-sensitive (servers and sockets with deadlines), or already parallel
   inside (adversarial-regressions, whose serial cases also time a server). *)
let alone =
  [ "adversarial-regressions"; "http server (compiled, end-to-end)";
    "http/1.1 RFC 9112 conformance (compiled, end-to-end)";
    "https server (compiled, end-to-end)"; "socket_timeout"; "tls_groups"; "tls_sigpipe" ]

(* Under MARCH_CI_SKIP_OS_INDEPENDENT=1 (CI's macOS job) only these groups run;
   the rest run on Linux only. See [Test_helpers.keep_os_sensitive].

   Kept: everything that compiles and runs a program, serves or connects, and
   the interpreted groups that reach the platform: files and directories, zlib
   and OpenSSL through the C stubs, clocks and timers, threads, and float/SIMD
   arithmetic (arm64).  The rest is typechecking, desugaring, lint and pure
   library code run in the interpreter. *)
let os_sensitive =
  alone
  @ [ "csv handle on panic"; "compress stdlib"; "crypto stdlib"; "file builtins";
      "file stdlib"; "dir stdlib"; "integration"; "vault stdlib"; "actor timers";
      "simd_vector"; "test-harness" ]

(* Test_helpers.run_groups: one process unless MARCH_TEST_PROCS=N. *)
let () =
  Test_helpers.run_groups "march-stdlib" ~alone
    (Test_helpers.keep_os_sensitive ~groups:os_sensitive
       (Test_stdlib_suite.stdlib_suites @ Test_http_native.suites @ Test_http1_rfc9112.suites
        @ Test_https_native.suites
        @ Test_socket_timeout.suites @ Test_http_keepalive_reuse.suites @ Test_tls_groups.suites @ Test_tls_sigpipe.suites))
