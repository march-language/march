(* Under MARCH_CI_SKIP_OS_INDEPENDENT=1 (CI's macOS job) only these groups run:
   OS handles and child processes, the `march test` and `march repl`
   subprocess cases (the latter with the JIT), and signals.  The rest is the
   interpreter, parser and TIR passes, which run on Linux only.
   See [Test_helpers.keep_os_sensitive]. *)
let () =
  Alcotest.run "march-eval"
    (Test_helpers.keep_os_sensitive Test_eval.eval_suites
       ~groups:[ "handle primitives"; "march_test_cli"; "signal_watch"; "repl integration" ])
