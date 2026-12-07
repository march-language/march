open March_refine

(* Orphan-probe mode (see lifecycle_suite): when re-exec'd with this env var,
   spawn a solver, report the z3 pid, and exit WITHOUT closing it — simulating
   a parent that dies with no cleanup.  Must run before Alcotest.run. *)
let () =
  if Sys.getenv_opt "MARCH_Z3_ORPHAN_PROBE" = Some "1" then begin
    (match Solver.create () with
     | None -> print_string "none\n"
     | Some t -> Printf.printf "%d\n" t.Solver.pid);
    exit 0
  end

let smoke_suite =
  [ Alcotest.test_case "library links" `Quick (fun () ->
        Alcotest.(check string) "version" "a0" Smt.version) ]

(* A VC asserting: (d > 0) ==> (d != 0).  We check validity by asserting the
   hypotheses and the NEGATED goal, then check-sat; unsat means valid. *)
let sample_vc : Smt.vc =
  { decls = [ ("d", Smt.SInt) ];
    assumptions = [ Smt.Gt (Smt.Const "d", Smt.IntLit 0) ];
    goal = Smt.Ne (Smt.Const "d", Smt.IntLit 0) }

let smt_suite =
  [ Alcotest.test_case "renders a term" `Quick (fun () ->
        Alcotest.(check string) "ge"
          "(>= _ 0)"
          (Smt.render (Smt.Ge (Smt.Const "_", Smt.IntLit 0))));

    Alcotest.test_case "renders negative int literal" `Quick (fun () ->
        Alcotest.(check string) "neg" "(- 3)" (Smt.render (Smt.IntLit (-3))));

    Alcotest.test_case "assertion_block negates the goal" `Quick (fun () ->
        Alcotest.(check string) "block"
          "(declare-const d Int)\n\
           (assert (> d 0))\n\
           (assert (not (not (= d 0))))\n"
          (Smt.assertion_block sample_vc)) ]

let model_suite =
  [ Alcotest.test_case "parses define-fun ints" `Quick (fun () ->
        let s =
          "(\n\
          \  (define-fun d () Int 0)\n\
          \  (define-fun i () Int 10)\n\
           )"
        in
        let m = Model.of_string s in
        Alcotest.(check (option string)) "d" (Some "0") (List.assoc_opt "d" m);
        Alcotest.(check (option string)) "i" (Some "10") (List.assoc_opt "i" m));

    Alcotest.test_case "parses negative and bool values" `Quick (fun () ->
        let s =
          "(model\n\
          \  (define-fun n () Int (- 3))\n\
          \  (define-fun b () Bool true)\n\
           )"
        in
        let m = Model.of_string s in
        Alcotest.(check (option string)) "n" (Some "(- 3)") (List.assoc_opt "n" m);
        Alcotest.(check (option string)) "b" (Some "true") (List.assoc_opt "b" m)) ]

(* Solver tests require a real z3 on PATH.  When absent (e.g. CI), they print a
   skip notice and pass — matching the spec's graceful-degradation design. *)
let with_solver name f =
  Alcotest.test_case name `Quick (fun () ->
      match Solver.create () with
      | None -> Printf.printf "\n[skip] %s: no z3 on PATH\n" name
      | Some s -> Fun.protect ~finally:(fun () -> Solver.close s) (fun () -> f s))

(* A VC whose preamble z3 rejects (unknown sort), used to prove that ONE bad VC
   does not take the shared solver channel down with it.  Before the fix, z3's
   `(error …)` line was read in place of the verdict, Solver.check raised, and
   Refine killed + respawned the solver twice before marking z3 unavailable for
   the WHOLE REST OF THE RUN — every later VC silently unchecked. *)
let bad_preamble = "(declare-const bogus NoSuchSort)"

let resync_suite =
  [ with_solver "malformed_query_is_rejected" (fun s ->
        (* The verdict after an error is computed against an incomplete state,
           so it must never be trusted: under definite-failure a bogus `sat`
           would be reported as a violation — a false positive.  It is
           [Rejected], not [Unknown]: an rlimit `unknown` is a deterministic
           answer and is cached, a rejected query never is. *)
        match Solver.check ~preamble:bad_preamble s sample_vc with
        | Solver.Rejected -> ()
        | Solver.Unknown -> Alcotest.fail "expected rejected, got unknown"
        | Solver.Unsat -> Alcotest.fail "expected rejected, got unsat"
        | Solver.Sat _ -> Alcotest.fail "expected rejected, got sat");

    with_solver "the channel resyncs: a later VC still checks correctly" (fun s ->
        ignore (Solver.check ~preamble:bad_preamble s sample_vc);
        (* Same solver, next VC.  If the channel were desynchronized this reads
           a stale line; if the solver were dead this raises. *)
        match Solver.check s sample_vc with
        | Solver.Unsat -> ()
        | Solver.Sat _ -> Alcotest.fail "desynced: expected unsat, got sat"
        | Solver.Unknown | Solver.Rejected -> Alcotest.fail "desynced: expected unsat, got unknown");

    with_solver "a bad VC does not disable checking for later ones (Refine)" (fun s ->
        ignore s;
        (* Drive the full Refine path, which is where the shutdown happened. *)
        let root = Filename.get_temp_dir_name () in
        (match Refine.discharge ~root ~preamble:bad_preamble sample_vc with
         | Refine.Unverified -> ()
         | Refine.Verified -> Alcotest.fail "expected unverified, got verified"
         | Refine.Refuted _ -> Alcotest.fail "expected unverified, got refuted");
        let later = Refine.discharge ~root sample_vc in
        (* Reap the shared solver this test spawned, so the lifecycle suite's
           child count isn't polluted by it. *)
        Refine.shutdown ();
        match later with
        | Refine.Verified -> ()
        | _ -> Alcotest.fail "later VC was silently left unchecked") ]

(* x³ > y³ + 7 ∧ x·y = 1234567: nonlinear, so a small rlimit runs out.
   Encoded as assumptions with a false goal, so check-sat asks exactly
   whether the two can hold together. *)
let cubic_vc : Smt.vc =
  let x = Smt.Const "x" and y = Smt.Const "y" in
  let cube t = Smt.Mul (t, Smt.Mul (t, t)) in
  { decls = [ ("x", Smt.SInt); ("y", Smt.SInt) ];
    assumptions =
      [ Smt.Gt (cube x, Smt.Add (cube y, Smt.IntLit 7));
        Smt.Eq (Smt.Mul (x, y), Smt.IntLit 1234567) ];
    goal = Smt.BoolLit false }

let contains s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

(* Fake z3s for the solver-failure cases: a script in its own temp dir. *)
let write_fake_z3 prefix body =
  let dir = Filename.temp_file prefix "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let fake = Filename.concat dir "z3" in
  Out_channel.with_open_bin fake (fun oc -> output_string oc ("#!/bin/sh\n" ^ body ^ "\n"));
  Unix.chmod fake 0o755;
  fake

let with_fake_z3 ?(backstop_ms = "1000") fake f =
  Refine.shutdown ();
  Refine.shared_solver := None;
  Unix.putenv "MARCH_Z3" fake;
  Unix.putenv "MARCH_Z3_BACKSTOP_MS" backstop_ms;
  Unix.putenv "XDG_CACHE_HOME" (Filename.concat (Filename.dirname fake) "cache");
  Fun.protect
    ~finally:(fun () ->
      Refine.shutdown ();
      Refine.shared_solver := None;
      Refine.solver_failure := None;
      Unix.putenv "MARCH_Z3" "";
      Unix.putenv "MARCH_Z3_BACKSTOP_MS" "";
      Unix.putenv "XDG_CACHE_HOME" "")
    f

let numbered_vc n : Smt.vc =
  { decls = [ ("d", Smt.SInt) ];
    assumptions = [ Smt.Gt (Smt.Const "d", Smt.IntLit n) ];
    goal = Smt.Ne (Smt.Const "d", Smt.IntLit 0) }

let rlimit_suite =
  [ with_solver "rlimit_exhaustion_is_unknown" (fun s ->
        let once () = Solver.check ~rlimit:3000 s cubic_vc in
        (match once () with
         | Solver.Unknown -> ()
         | _ -> Alcotest.fail "expected unknown under rlimit 3000");
        (* The same query again: the counter is reset per query, so the
           verdict cannot depend on what ran before. *)
        match once () with
        | Solver.Unknown -> ()
        | _ -> Alcotest.fail "rlimit verdict was not deterministic");
    with_solver "rlimit_is_per_query" (fun s ->
        (* A run of cheap queries must not exhaust a limit meant for one. *)
        for _ = 1 to 30 do
          match Solver.check ~rlimit:200_000 s sample_vc with
          | Solver.Unsat -> ()
          | _ -> Alcotest.fail "a cheap query ran out of rlimit: the counter is not reset per query"
        done);
    with_solver "no_timeout_option_sent" (fun s ->
        let log = Filename.temp_file "march_z3_session" ".smt2" in
        Unix.putenv "MARCH_REFINE_Z3_LOG" log;
        Fun.protect ~finally:(fun () -> Unix.putenv "MARCH_REFINE_Z3_LOG" "") (fun () ->
            ignore (Solver.check s sample_vc));
        let sent = In_channel.with_open_bin log In_channel.input_all in
        Alcotest.(check bool) "sends :rlimit" true (contains sent ":rlimit");
        Alcotest.(check bool) "sends (reset)" true (contains sent "(reset)");
        Alcotest.(check bool) "no :timeout" false (contains sent ":timeout"));
    Alcotest.test_case "hang_raises_hung" `Quick (fun () ->
        let dir = Filename.temp_file "march_z3_hang" "" in
        Sys.remove dir;
        Unix.mkdir dir 0o755;
        let fake = Filename.concat dir "z3" in
        Out_channel.with_open_bin fake (fun oc ->
            (* No exec: the shell keeps stdout open while cat swallows stdin, so
               the driver sees silence, not end-of-file. *)
            output_string oc "#!/bin/sh\n[ \"$1\" = --version ] && { echo 'Z3 version 4.16.0 - 64 bit'; exit 0; }\ncat > /dev/null\n");
        Unix.chmod fake 0o755;
        Unix.putenv "MARCH_Z3" fake;
        Unix.putenv "MARCH_Z3_BACKSTOP_MS" "500";
        Fun.protect
          ~finally:(fun () -> Unix.putenv "MARCH_Z3" ""; Unix.putenv "MARCH_Z3_BACKSTOP_MS" "")
          (fun () ->
            match Solver.create () with
            | None -> Alcotest.fail "fake z3 did not start"
            | Some s ->
                let t0 = Unix.gettimeofday () in
                let hung = try ignore (Solver.check s sample_vc); false with Solver.Hung -> true in
                let dt = Unix.gettimeofday () -. t0 in
                Solver.close s;
                Alcotest.(check bool) "raises Hung" true hung;
                Alcotest.(check bool) "within 2 s" true (dt < 2.0)));
    (* A query that outlives the backstop costs only itself: it is not
       retried (the same query would hang again), not cached, and the next
       query gets a fresh z3.  Before, two hangs in a row disabled z3 for the
       rest of the run, so one starved query on a loaded machine left every
       later obligation unchecked. *)
    Alcotest.test_case "a_hung_query_costs_only_itself" `Quick (fun () ->
        let dir = Filename.temp_file "march_z3_hang1" "" in
        Sys.remove dir;
        Unix.mkdir dir 0o755;
        let fake = Filename.concat dir "z3" in
        (* Answers `unsat` to every query, except one that declares
           `hangme`, where it stops reading and answering. *)
        Out_channel.with_open_bin fake (fun oc ->
            output_string oc
              "#!/bin/sh\n[ \"$1\" = --version ] && { echo 'Z3 version 4.16.0 - 64 bit'; exit 0; }\nh=0\nwhile read l; do case \"$l\" in *hangme*) h=1;; \"(check-sat)\"*) \
               if [ $h = 1 ]; then cat > /dev/null; fi; echo unsat;; esac; done\n");
        Unix.chmod fake 0o755;
        let root = Filename.concat dir "root" in
        let vc name n : Smt.vc =
          { decls = [ (name, Smt.SInt) ];
            assumptions = [ Smt.Gt (Smt.Const name, Smt.IntLit n) ];
            goal = Smt.Ne (Smt.Const name, Smt.IntLit 0) }
        in
        Refine.shutdown ();
        Unix.putenv "MARCH_Z3" fake;
        (* Long enough that a fresh fake (a shell script) always answers in
           time on a loaded machine; only `hangme` should outlive it. *)
        Unix.putenv "MARCH_Z3_BACKSTOP_MS" "1000";
        Fun.protect
          ~finally:(fun () ->
            Refine.shutdown ();
            Refine.solver_failure := None;
            Unix.putenv "MARCH_Z3" "";
            Unix.putenv "MARCH_Z3_BACKSTOP_MS" "")
          (fun () ->
            let out v = match Refine.discharge ~root v with
              | Refine.Verified -> "verified" | Refine.Refuted _ -> "refuted" | Refine.Unverified -> "unverified" in
            Alcotest.(check string) "first hang" "unverified" (out (vc "hangme" 1));
            Alcotest.(check string) "second hang" "unverified" (out (vc "hangme" 2));
            Alcotest.(check string) "a later query is still checked" "verified" (out (vc "d" 3));
            Alcotest.(check bool) "a hung query is not cached" true
              (Vc_cache.lookup ~root (Vc_cache.key_of_vc (vc "hangme" 1)) = None);
            Alcotest.(check (option string)) "recorded for the warning"
              (Some "stopped responding") !Refine.solver_failure));
    (* A z3 that hangs on EVERY query must not cost a backstop per query for
       the whole run: after three hangs in a row with no answer between them,
       z3 is given up on for the run. *)
    Alcotest.test_case "a_wedged_z3_is_given_up_on" `Quick (fun () ->
        let fake = write_fake_z3 "march_z3_wedged"
            "[ \"$1\" = --version ] && { echo 'Z3 version 4.16.0 - 64 bit'; exit 0; }\ncat > /dev/null" in
        let root = Filename.concat (Filename.dirname fake) "root" in
        with_fake_z3 ~backstop_ms:"300" fake (fun () ->
            let t0 = Unix.gettimeofday () in
            for n = 1 to 8 do
              match Refine.discharge ~root (numbered_vc n) with
              | Refine.Unverified -> ()
              | _ -> Alcotest.fail "a wedged z3 cannot verify"
            done;
            let dt = Unix.gettimeofday () -. t0 in
            Alcotest.(check bool)
              (Printf.sprintf "8 queries cost about 3 backstops, not 8 (took %.1f s)" dt)
              true (dt < 2.0)));
    (* z3 4.16.0 answers `sat` and then loops without end in `(get-model)`
       when the model needs a fresh value of a datatype with a Float64 field.
       The verdict is in hand, so the query is refuted without its values,
       after a short wait and with no solver warning; before, it cost the
       whole hang backstop and counted as z3 having stopped responding. *)
    Alcotest.test_case "a_model_that_never_comes_keeps_its_verdict" `Quick (fun () ->
        (* `sat` to every query; no answer to `(get-model)` once the query
           declared a datatype with a Float64 field. *)
        let fake = write_fake_z3 "march_z3_nomodel"
            "[ \"$1\" = --version ] && { echo 'Z3 version 4.16.0 - 64 bit'; exit 0; }\nh=0\nwhile read l; do case \"$l\" in \"(reset)\"*) h=0;; \"(declare-datatypes\"*Float64*) h=1;; \"(check-sat\"*) echo sat;; \"(get-model)\"*) \
             if [ $h = 1 ]; then cat > /dev/null; fi; echo '()';; esac; done" in
        let root = Filename.concat (Filename.dirname fake) "root" in
        let preamble = "(declare-datatypes ((T 0)) (((mk (f0 Float64) (f1 Bool)))))" in
        with_fake_z3 ~backstop_ms:"30000" fake (fun () ->
            Unix.putenv "MARCH_Z3_MODEL_BACKSTOP_MS" "300";
            Fun.protect ~finally:(fun () -> Unix.putenv "MARCH_Z3_MODEL_BACKSTOP_MS" "") (fun () ->
                let t0 = Unix.gettimeofday () in
                (match Refine.discharge ~root ~preamble (numbered_vc 1) with
                 | Refine.Refuted [] -> ()
                 | _ -> Alcotest.fail "sat without a model is refuted, with no values");
                Alcotest.(check bool) "did not wait for the hang backstop" true (Unix.gettimeofday () -. t0 < 5.0);
                Alcotest.(check (option string)) "not a solver failure" None !Refine.solver_failure;
                (match Refine.discharge ~root (numbered_vc 2) with
                 | Refine.Refuted _ -> ()
                 | _ -> Alcotest.fail "the next query gets a fresh z3");
                Alcotest.(check bool) "the verdict is cached" true
                  (Vc_cache.lookup ~root (Vc_cache.key_of_vc ~preamble (numbered_vc 1)) <> None))));
    (* The same against the real z3: a list of tuples with a Float field. *)
    with_solver "float_datatype_model_does_not_hang" (fun _ ->
        let root = Filename.concat (Filename.get_temp_dir_name ()) (Printf.sprintf "march_fdt_%d" (Unix.getpid ())) in
        let preamble =
          "(declare-datatypes ((T 0)) (((mk (f0 Float64) (f1 Bool)))))\n\
           (declare-datatypes ((L 0)) (((Nil) (Cons (hd T) (tl L)))))\n\
           (declare-fun g (L) L)\n(declare-const a L)\n(declare-const b L)\n(declare-const c L)\n\
           (assert (distinct a b c (g a)))" in
        Refine.shutdown ();
        Unix.putenv "MARCH_Z3_MODEL_BACKSTOP_MS" "500";
        Fun.protect
          ~finally:(fun () -> Refine.shutdown (); Unix.putenv "MARCH_Z3_MODEL_BACKSTOP_MS" "")
          (fun () ->
            let t0 = Unix.gettimeofday () in
            let vc : Smt.vc =
              { decls = [ ("d", Smt.SInt) ];
                assumptions = [ Smt.Gt (Smt.Const "d", Smt.IntLit 1) ];
                goal = Smt.Ne (Smt.Const "d", Smt.IntLit 5) }
            in
            (match Refine.discharge ~root ~preamble vc with
             | Refine.Refuted _ -> ()
             | _ -> Alcotest.fail "the query is satisfiable");
            Alcotest.(check bool) "answered promptly" true (Unix.gettimeofday () -. t0 < 10.0);
            Alcotest.(check (option string)) "not a solver failure" None !Refine.solver_failure));
    (* A z3 that answers queries but whose `--version` fails has no identity:
       its verdicts must not be stored (they would sit under the "noz3" key and
       be served, silently, to a later run that has no z3 at all). *)
    Alcotest.test_case "no_identity_no_cache_write" `Quick (fun () ->
        let fake = write_fake_z3 "march_z3_noversion"
            "[ \"$1\" = --version ] && exit 1\nwhile read l; do case \"$l\" in \"(check-sat\"*) echo unsat;; esac; done" in
        let root = Filename.concat (Filename.dirname fake) "root" in
        with_fake_z3 fake (fun () ->
            (match Refine.discharge ~root (numbered_vc 1) with
             | Refine.Verified -> ()
             | _ -> Alcotest.fail "the fake answers unsat");
            Alcotest.(check bool) "nothing stored" false
              (Sys.file_exists (Vc_cache.cache_dir ~root))));
    (* One line of z3 output longer than the reader's 64 KB buffer (a large
       model value) must be read, not treated as a dead solver. *)
    Alcotest.test_case "a_long_model_line_is_read" `Quick (fun () ->
        let big = String.make 100_000 '7' in
        let fake = write_fake_z3 "march_z3_longline"
            (Printf.sprintf
               "[ \"$1\" = --version ] && { echo 'Z3 version 4.16.0 - 64 bit'; exit 0; }\n\
                while read l; do case \"$l\" in \"(check-sat\"*) echo sat;; \"(get-model\"*) \
                echo '('; echo '  (define-fun d () Int %s)'; echo ')';; esac; done" big) in
        with_fake_z3 fake (fun () ->
            match Solver.create () with
            | None -> Alcotest.fail "fake did not start"
            | Some s ->
                let r = try Some (Solver.check s sample_vc) with _ -> None in
                Solver.close s;
                match r with
                | Some (Solver.Sat m) ->
                    Alcotest.(check (option int)) "the whole value" (Some 100_000)
                      (Option.map String.length (List.assoc_opt "d" m))
                | _ -> Alcotest.fail "the long line was not read")) ]

let solver_suite =
  [ with_solver "valid VC is unsat (verified)" (fun s ->
        let vc : Smt.vc =
          { decls = [ ("d", Smt.SInt) ];
            assumptions = [ Smt.Gt (Smt.Const "d", Smt.IntLit 0) ];
            goal = Smt.Ne (Smt.Const "d", Smt.IntLit 0) }
        in
        match Solver.check s vc with
        | Solver.Unsat -> ()
        | Solver.Sat _ -> Alcotest.fail "expected unsat, got sat"
        | Solver.Unknown | Solver.Rejected -> Alcotest.fail "expected unsat, got unknown");

    with_solver "invalid VC is sat with d=0 counterexample" (fun s ->
        let vc : Smt.vc =
          { decls = [ ("d", Smt.SInt) ];
            assumptions = [];
            goal = Smt.Ne (Smt.Const "d", Smt.IntLit 0) }
        in
        match Solver.check s vc with
        | Solver.Sat model ->
            Alcotest.(check (option string)) "d=0" (Some "0")
              (List.assoc_opt "d" model)
        | Solver.Unsat -> Alcotest.fail "expected sat, got unsat"
        | Solver.Unknown | Solver.Rejected -> Alcotest.fail "expected sat, got unknown");

    with_solver "two checks on one process are independent" (fun s ->
        let valid : Smt.vc =
          { decls = [ ("x", Smt.SInt) ];
            assumptions = [ Smt.Ge (Smt.Const "x", Smt.IntLit 1) ];
            goal = Smt.Gt (Smt.Const "x", Smt.IntLit 0) }
        in
        let invalid : Smt.vc =
          { decls = [ ("x", Smt.SInt) ]; assumptions = []; goal =
            Smt.Gt (Smt.Const "x", Smt.IntLit 0) }
        in
        (match Solver.check s valid with
         | Solver.Unsat -> ()
         | _ -> Alcotest.fail "valid VC should be unsat");
        (match Solver.check s invalid with
         | Solver.Sat _ -> ()
         | _ -> Alcotest.fail "invalid VC should be sat (push/pop leaked?)")) ]

let cache_suite =
  (* Unique temp root per process to avoid concurrent-session collisions. *)
  let root =
    Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march_refine_cache_%d" (Unix.getpid ()))
  in
  let vc : Smt.vc =
    { decls = [ ("d", Smt.SInt) ]; assumptions = []; goal =
      Smt.Ne (Smt.Const "d", Smt.IntLit 0) }
  in
  [ Alcotest.test_case "key is stable for equal VCs" `Quick (fun () ->
        Alcotest.(check string) "key" (Vc_cache.key_of_vc vc)
          (Vc_cache.key_of_vc vc));

    Alcotest.test_case "miss then store then hit (unsat)" `Quick (fun () ->
        let key = Vc_cache.key_of_vc vc in
        Alcotest.(check bool) "initial miss" true
          (Vc_cache.lookup ~root key = None);
        Vc_cache.store ~root key Solver.Unsat;
        Alcotest.(check bool) "hit unsat" true
          (Vc_cache.lookup ~root key = Some Solver.Unsat));

    (* `unknown` is the ABSENCE of an answer, not an answer, and persisting it
       is what let a warm cache mask refinement regression tests: a malformed
       VC yields Unknown (see the solver-resync suite), and caching that froze
       the resulting SKIP into the project's cache, where it silently outlived
       the compiler bug that caused it.  It is also nondeterministic — the
       solver runs under a wall-clock timeout, so machine load can decide it. *)
    with_solver "unknown_is_cached_rejected_is_not" (fun _s ->
        let unk_root =
          Filename.concat (Filename.get_temp_dir_name ())
            (Printf.sprintf "march_refine_unk_%d" (Unix.getpid ()))
        in
        let saved = !Refine.default_rlimit in
        Fun.protect ~finally:(fun () -> Refine.default_rlimit := saved) (fun () ->
            Refine.default_rlimit := 3000;
            (match Refine.discharge ~root:unk_root cubic_vc with
             | Refine.Unverified -> ()
             | _ -> Alcotest.fail "expected Unverified under rlimit 3000");
            Alcotest.(check bool) "rlimit unknown is cached" true
              (Vc_cache.lookup ~root:unk_root (Vc_cache.key_of_vc cubic_vc) = Some Solver.Unknown));
        let bad = "(declare-const bogus NoSuchSort)" in
        (match Refine.discharge ~root:unk_root ~preamble:bad vc with
         | Refine.Unverified -> ()
         | _ -> Alcotest.fail "expected Unverified from a malformed VC");
        Refine.shutdown ();
        Alcotest.(check bool) "rejected is not cached" true
          (Vc_cache.lookup ~root:unk_root (Vc_cache.key_of_vc ~preamble:bad vc)
           = None));

    (* The converse: real verdicts must still be cached, or we trade a
       correctness bug for a performance regression. *)
    with_solver "a real verdict IS still cached" (fun _s ->
        let ok_root =
          Filename.concat (Filename.get_temp_dir_name ())
            (Printf.sprintf "march_refine_ok_%d" (Unix.getpid ()))
        in
        ignore (Refine.discharge ~root:ok_root vc);
        Refine.shutdown ();
        Alcotest.(check bool) "cache entry present" true
          (Vc_cache.lookup ~root:ok_root (Vc_cache.key_of_vc vc) <> None));

    (* Under an rlimit, `unknown` is a deterministic answer about fixed SMT
       text, z3 version and limit, so a stored one is served.  Entries from
       before the rlimit (when `unknown` could mean "the machine was busy")
       sit under keys without the z3 identity and are never looked up. *)
    Alcotest.test_case "a stored unknown is served" `Quick
      (fun () ->
        let key = Vc_cache.key_of_vc { vc with Smt.assumptions = [ Smt.BoolLit true ] } in
        Vc_cache.store ~root key Solver.Unknown;
        Alcotest.(check bool) "served" true
          (Vc_cache.lookup ~root key = Some Solver.Unknown));

    Alcotest.test_case "round-trips a sat model" `Quick (fun () ->
        let key = "ff" ^ String.make 62 'a' in
        let r = Solver.Sat [ ("d", "0"); ("i", "10") ] in
        Vc_cache.store ~root key r;
        Alcotest.(check bool) "hit sat" true
          (Vc_cache.lookup ~root key = Some r));

    (* Entries are written to a temp file and renamed into place, so a
       concurrent reader sees the old entry or the new one, never half a
       model.  Overwriting must replace the entry and leave no temp file. *)
    Alcotest.test_case "store replaces an entry and leaves no temp file" `Quick (fun () ->
        let key = "fe" ^ String.make 62 'b' in
        Vc_cache.store ~root key (Solver.Sat [ ("d", "0") ]);
        Vc_cache.store ~root key Solver.Unsat;
        Vc_cache.store_core ~root key [ "a"; "b" ];
        Alcotest.(check bool) "second store wins" true
          (Vc_cache.lookup ~root key = Some Solver.Unsat);
        Alcotest.(check (option (list string))) "core" (Some [ "a"; "b" ])
          (Vc_cache.lookup_core ~root key);
        let dir = Filename.dirname (Vc_cache.path_for ~root key) in
        let tmps =
          Array.to_list (Sys.readdir dir) |> List.filter (fun f -> Filename.check_suffix f ".tmp")
        in
        Alcotest.(check (list string)) "no temp files" [] tmps) ]

let refine_suite =
  let root =
    Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march_refine_disc_%d" (Unix.getpid ()))
  in
  [ Alcotest.test_case "cached unsat returns Verified without a solver" `Quick
      (fun () ->
        (* Pre-seed the cache so discharge never needs z3 — keeps this case
           green in CI.  A subsequent lookup must report Verified. *)
        let vc : Smt.vc =
          { decls = [ ("d", Smt.SInt) ];
            assumptions = [ Smt.Gt (Smt.Const "d", Smt.IntLit 0) ];
            goal = Smt.Ne (Smt.Const "d", Smt.IntLit 0) }
        in
        Vc_cache.store ~root (Vc_cache.key_of_vc vc) Solver.Unsat;
        match Refine.discharge ~root vc with
        | Refine.Verified -> ()
        | Refine.Refuted _ -> Alcotest.fail "expected Verified, got Refuted"
        | Refine.Unverified -> Alcotest.fail "expected Verified, got Unverified");

    Alcotest.test_case "cached sat returns Refuted with model" `Quick (fun () ->
        let vc : Smt.vc =
          { decls = [ ("d", Smt.SInt) ]; assumptions = []; goal =
            Smt.Ne (Smt.Const "d", Smt.IntLit 0) }
        in
        Vc_cache.store ~root (Vc_cache.key_of_vc vc)
          (Solver.Sat [ ("d", "0") ]);
        match Refine.discharge ~root vc with
        | Refine.Refuted model ->
            Alcotest.(check (option string)) "d=0" (Some "0")
              (List.assoc_opt "d" model)
        | _ -> Alcotest.fail "expected Refuted");

    (* Ground fast path.  Each case pre-seeds the cache with the OPPOSITE of
       the fast path's answer, so the outcome shows which one ran — no z3 and
       no dependence on machine load (the timeout that made `random_hex(8)`
       report "solver-undecided" is exactly what the fast path removes). *)
    Alcotest.test_case "closed true goal is Verified before the cache/solver"
      `Quick (fun () ->
        let vc : Smt.vc =
          { decls = []; assumptions = []; goal = Smt.Ge (Smt.IntLit 8, Smt.IntLit 0) }
        in
        Vc_cache.store ~root (Vc_cache.key_of_vc vc) (Solver.Sat []);
        match Refine.discharge ~root vc with
        | Refine.Verified -> ()
        | _ -> Alcotest.fail "`8 >= 0` must be Verified without asking the solver");

    Alcotest.test_case "closed negated-false goal is Verified (violation direction)"
      `Quick (fun () ->
        (* The caller's ¬G discharge for `random_hex(-1)`. *)
        let vc : Smt.vc =
          { decls = []; assumptions = [];
            goal = Smt.Not (Smt.Ge (Smt.IntLit (-1), Smt.IntLit 0)) }
        in
        Vc_cache.store ~root (Vc_cache.key_of_vc vc) (Solver.Sat []);
        match Refine.discharge ~root vc with
        | Refine.Verified -> ()
        | _ -> Alcotest.fail "`not (-1 >= 0)` must be Verified");

    Alcotest.test_case "closed false goal still goes to the solver" `Quick (fun () ->
        (* Contradictory assumptions make even a false goal Verified, which
           only the solver can see — so false must not be short-circuited. *)
        let vc : Smt.vc =
          { decls = []; assumptions = []; goal = Smt.Ge (Smt.IntLit (-1), Smt.IntLit 0) }
        in
        Vc_cache.store ~root (Vc_cache.key_of_vc vc) Solver.Unsat;
        match Refine.discharge ~root vc with
        | Refine.Verified -> ()
        | _ -> Alcotest.fail "expected the seeded (solver) verdict");

    Alcotest.test_case "integer overflow falls back to the solver" `Quick (fun () ->
        (* SMT ints are unbounded: max_int + 1 < 0 is FALSE.  Wrapping OCaml
           arithmetic would make it true and wrongly short-circuit. *)
        let vc : Smt.vc =
          { decls = []; assumptions = [];
            goal = Smt.Lt (Smt.Add (Smt.IntLit max_int, Smt.IntLit 1), Smt.IntLit 0) }
        in
        Vc_cache.store ~root (Vc_cache.key_of_vc vc) (Solver.Sat []);
        match Refine.discharge ~root vc with
        | Refine.Refuted _ -> ()
        | _ -> Alcotest.fail "overflowing ground goal must not be evaluated");

    Alcotest.test_case "division is left to the solver (Euclidean semantics)" `Quick
      (fun () ->
        (* SMT `div` is Euclidean: (div -7 2) = -4, OCaml's -7 / 2 = -3. *)
        let vc : Smt.vc =
          { decls = []; assumptions = [];
            goal = Smt.Eq (Smt.DivLit (Smt.IntLit (-7), 2), Smt.IntLit (-3)) }
        in
        Vc_cache.store ~root (Vc_cache.key_of_vc vc) (Solver.Sat []);
        match Refine.discharge ~root vc with
        | Refine.Refuted _ -> ()
        | _ -> Alcotest.fail "division must not be ground-evaluated") ]


(* ── Cache keys: z3 version, rlimit and platform, never the z3 path ─────── *)
let fake_dir_counter = ref 0

let fake_z3_with ?log version =
  incr fake_dir_counter;
  let dir = Filename.temp_file (Printf.sprintf "march_z3_key%d_" !fake_dir_counter) "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let p = Filename.concat dir "z3" in
  let logging = match log with Some l -> Printf.sprintf "echo x >> %s\n" l | None -> "" in
  Out_channel.with_open_bin p (fun oc ->
      output_string oc (Printf.sprintf "#!/bin/sh\n%secho 'Z3 version %s - 64 bit'\n" logging version));
  Unix.chmod p 0o755;
  p

let with_z3 path f =
  let cache = Filename.temp_file "march_z3_probe" "" in
  Sys.remove cache;
  Unix.putenv "MARCH_Z3" path;
  Unix.putenv "XDG_CACHE_HOME" cache;
  Fun.protect ~finally:(fun () -> Unix.putenv "MARCH_Z3" ""; Unix.putenv "XDG_CACHE_HOME" "") f

let key_suite =
  [ Alcotest.test_case "key_changes_with_version" `Quick (fun () ->
        let a = with_z3 (fake_z3_with "4.16.0") (fun () -> Vc_cache.key_of_vc sample_vc) in
        let b = with_z3 (fake_z3_with "4.16.1") (fun () -> Vc_cache.key_of_vc sample_vc) in
        Alcotest.(check bool) "different keys" true (a <> b));
    Alcotest.test_case "key_changes_with_rlimit" `Quick (fun () ->
        let z3 = fake_z3_with "4.16.0" in
        let saved = !Refine.default_rlimit in
        Fun.protect ~finally:(fun () -> Refine.default_rlimit := saved) (fun () ->
            let a = with_z3 z3 (fun () -> Vc_cache.key_of_vc sample_vc) in
            Refine.default_rlimit := saved + 1;
            let b = with_z3 z3 (fun () -> Vc_cache.key_of_vc sample_vc) in
            Alcotest.(check bool) "different keys" true (a <> b)));
    Alcotest.test_case "key_has_no_path" `Quick (fun () ->
        let a = with_z3 (fake_z3_with "4.16.0") (fun () -> Vc_cache.key_of_vc sample_vc) in
        let b = with_z3 (fake_z3_with "4.16.0") (fun () -> Vc_cache.key_of_vc sample_vc) in
        Alcotest.(check string) "same key" a b);
    (* The build-cache tag must be the same before and after a build: a
       build probes z3 (every run checks the stdlib's obligations), so a tag
       that said "unprobed" until then made a fresh machine's second build miss
       the source-level cache.  It probes itself, at most once per z3 binary. *)
    Alcotest.test_case "cas_tag_is_stable_across_a_build" `Quick (fun () ->
        let log = Filename.temp_file "march_z3_calls" "" in
        let z3 = fake_z3_with ~log "4.16.0" in
        with_z3 z3 (fun () ->
            let before = Solver.cas_tag () in
            ignore (Solver.probe_version z3);
            Solver.clear_probe_memo ();
            let after = Solver.cas_tag () in
            Alcotest.(check (list string)) "same tag" before after;
            Alcotest.(check bool) "carries the version" true
              (List.exists (fun t -> contains t "4.16.0") before);
            Alcotest.(check string) "z3 run once" "x\n"
              (In_channel.with_open_bin log In_channel.input_all)));
    (* Entries written before the version entered the key (some holding
       `unknown`, which was then a wall-clock accident) sit under the old
       key and must never be served. *)
    with_solver "old_cache_entries_are_not_served" (fun _s ->
        let root = Filename.temp_file "march_refine_oldkey" "" in
        Sys.remove root;
        Unix.mkdir root 0o755;
        let invalid : Smt.vc =
          { decls = [ ("d", Smt.SInt) ]; assumptions = []; goal = Smt.Ne (Smt.Const "d", Smt.IntLit 0) }
        in
        let old_key = March_cas.Blake3.hash_string ("" ^ "\n" ^ Smt.assertion_block invalid) in
        Vc_cache.store ~root old_key Solver.Unsat;
        let r = Refine.discharge ~root invalid in
        Refine.shutdown ();
        match r with
        | Refine.Refuted _ -> ()
        | Refine.Verified -> Alcotest.fail "served a verdict stored under the old key"
        | Refine.Unverified -> Alcotest.fail "expected refuted") ]


(* ── Solver-process lifecycle (regression: 2026-07 z3 orphan leak) ────────
   Every compile/check run used to leave one immortal z3: the shared solver
   was never closed, and the child inherited the write end of its own stdin
   pipe (no cloexec), so it never saw EOF after the parent died. *)

(* Pids of z3 processes whose parent is THIS test binary. *)
let z3_children () : int list =
  let ic =
    Unix.open_process_in
      (Printf.sprintf "pgrep -P %d -x z3" (Unix.getpid ()))
  in
  let rec loop acc =
    match input_line ic with
    | line -> loop (int_of_string (String.trim line) :: acc)
    | exception End_of_file -> acc
  in
  let pids = loop [] in
  ignore (Unix.close_process_in ic);
  pids

let mkdtemp prefix =
  let d = Filename.temp_file prefix "" in
  Sys.remove d;
  Unix.mkdir d 0o700;
  d

let lifecycle_suite =
  [ Alcotest.test_case "shared solver: 1 child while solving, 0 after shutdown"
      `Quick (fun () ->
        match Solver.create () with
        | None -> Printf.printf "\n[skip] solver lifecycle: no z3 on PATH\n"
        | Some probe ->
            Solver.close probe;
            let root = mkdtemp "march_refine_leak" in
            (* Distinct VCs (d > n ==> d != 0) so each one misses the disk
               cache and actually exercises the shared solver. *)
            List.iter
              (fun n ->
                let vc : Smt.vc =
                  { decls = [ ("d", Smt.SInt) ];
                    assumptions = [ Smt.Gt (Smt.Const "d", Smt.IntLit n) ];
                    goal = Smt.Ne (Smt.Const "d", Smt.IntLit 0) }
                in
                match Refine.discharge ~root vc with
                | Refine.Verified -> ()
                | _ -> Alcotest.fail "expected Verified")
              [ 1; 2; 3 ];
            Alcotest.(check int) "one z3 child while shared solver is live" 1
              (List.length (z3_children ()));
            Refine.shutdown ();
            Alcotest.(check int) "no z3 children after shutdown" 0
              (List.length (z3_children ())));

    Alcotest.test_case "z3 dies when parent exits without closing it" `Quick
      (fun () ->
        (* Re-exec this binary in orphan-probe mode: it spawns a solver,
           prints the z3 pid, and exits with NO cleanup.  With cloexec pipes
           the orphaned z3 must see EOF on stdin and exit promptly; before
           the fix it inherited its own stdin write end and lived forever. *)
        let out_r, out_w = Unix.pipe ~cloexec:true () in
        let self = Sys.executable_name in
        let env =
          Array.append (Unix.environment ()) [| "MARCH_Z3_ORPHAN_PROBE=1" |]
        in
        let child =
          Unix.create_process_env self [| self |] env Unix.stdin out_w
            Unix.stderr
        in
        Unix.close out_w;
        let ic = Unix.in_channel_of_descr out_r in
        let line = try input_line ic with End_of_file -> "none" in
        ignore (Unix.waitpid [] child);
        close_in ic;
        match int_of_string_opt (String.trim line) with
        | None -> Printf.printf "\n[skip] orphan probe: no z3 on PATH\n"
        | Some z3_pid ->
            let alive pid =
              try
                Unix.kill pid 0;
                true
              with Unix.Unix_error (Unix.ESRCH, _, _) -> false
            in
            let deadline = Unix.gettimeofday () +. 5.0 in
            let rec wait_dead () =
              if not (alive z3_pid) then true
              else if Unix.gettimeofday () > deadline then false
              else begin
                ignore (Unix.select [] [] [] 0.05);
                wait_dead ()
              end
            in
            let died = wait_dead () in
            if not died then (try Unix.kill z3_pid Sys.sigkill with _ -> ());
            Alcotest.(check bool) "orphaned z3 exits on parent death" true died)
  ]

let () =
  Alcotest.run "march-refine"
    [ ("smoke", smoke_suite);
      ("smt", smt_suite);
      ("model", model_suite);
      ("solver", solver_suite);
      ("rlimit", rlimit_suite);
      ("keys", key_suite);
      ("solver-resync", resync_suite);
      ("cache", cache_suite);
      ("refine", refine_suite);
      ("lifecycle", lifecycle_suite) ]
