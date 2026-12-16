(* The dependency-grants loader and package membership (ocap phase 6):
   test/test_dep_grants.ml.  Its own runner, run by CI's `forge` shard (see
   the run_dep_grants stanza in test/dune).

   Under MARCH_CI_SKIP_OS_INDEPENDENT=1 (CI's macOS job) only these cases run:
   real paths through symlinks (macOS's /tmp is one), and the ones whose
   subject is a native, --jit or REPL-JIT run of a framed program.  The rest
   is `march --check` and assertions on the TIR.
   See [Test_helpers.keep_os_sensitive]. *)
let () =
  Alcotest.run "march-dep-grants"
    (Test_helpers.keep_os_sensitive Test_dep_grants.tests ~groups:[]
       ~cases:
         [ ("dep_grants", [ "membership_symlink"; "membership_symlink_escape" ]);
           ( "frames",
             [ "a nested grant's frame, native, JS and --jit";
               "a nested grant's frame, REPL (interp and JIT)";
               "a nested grant's frame, JIT REPL typed lines";
               "a scoped grant refuses at run time, native, JS, interp and --jit";
               "a dep's actors, tasks and panics run under the grant";
               "an extern under a grant without IO.Foreign is refused at run time" ] );
           ( "forge",
             [ "forge build writes the grants and the program is refused";
               "a symlink out of a granted root is refused";
               "the REPL refuses an entry that breaks its grants" ] ) ])
