(* The proofs beside the work that follows them (bin/proof_overlap.ml).

   An overlapped build must be told apart from one that proves first only by
   its speed.  Each case runs the real compiler with MARCH_PROOF_OVERLAP=1
   (whatever the machine's CPU count) against MARCH_PROOF_OVERLAP=0:

   - the same text, exit status, IR and behaviour for an accepted program, a
     program the proofs reject, one the back end rejects, and one both do;
     also when the proof child dies or cannot be started;
   - a proof that fails after code generation has finished leaves nothing: no
     output, no cache entry, no side file, the last build's IR as it was;
   - a cancelled build leaves no process and no temporary file;
   - builds that read proof results (hot reload) have the same manifest;
   - a cached replay prints what the build printed. *)

open Test_units

(* Refinement: accepted, and rejected.  Each also calls a deprecated function,
   so that there is a front-end warning to put in the right place. *)
let program ?(arg = "2") ?(extra = "") ?(also = "") () = Printf.sprintf {|mod Prog do
  needs IO.Console
  mod Old do
    @[deprecated("use safe_div")]
    fn old(a : Int) : Int do a end
  end
  fn safe_div(a : Int, b : {Int | _ != 0}) : Int do a / b end
%s
  fn main() needs IO.Console do
%s
    println(int_to_string(safe_div(Old.old(10), %s)))
  end
end
|} extra also arg

let good = program ()
let bad = program ~arg:"0" ()

(* The allocation contract is judged on lowered code, by the parent. *)
let allocates = {|
  @[no_alloc]
  fn make_pair(a : Int, b : Int) : (Int, Int) do (a, b) end
|}
let bad_later = program ~extra:allocates ()
let bad_both = program ~arg:"0" ~extra:allocates ()

let write_prog dir src = write_file (Filename.concat dir "prog.march") src

(* Several units under MARCH_UNITS=2: [Test_units]' helper module is one. *)
let split ?arg ?extra () =
  program ?arg ?extra
    ~also:"    println(int_to_string(Helper.total(Cons(Helper.Rect(3, 4), Nil), 0) + Helper.leak_growth()))" ()

type outcome = { rc : int; out : string; err : string }

(* A HOME whose stdlib and runtime caches are filled, once for the group: a
   cold one costs each build the typecheck of the whole stdlib.  A run's own
   HOME links to them and keeps its artifacts, objects and proofs to itself. *)
let warm_home = lazy (
  let home = Filename.temp_dir "march_overlap_home" "" in
  at_exit (fun () -> rm_rf home);
  write_prog home good;
  let cmd = Printf.sprintf "cd %s && env HOME=%s %s --compile -o warm prog.march > warm.log 2>&1"
      (Filename.quote home) (Filename.quote home) (Filename.quote compiler_exe) in
  if Sys.command cmd <> 0 then
    Alcotest.failf "warm-up build failed:\n%s" (read_file (Filename.concat home "warm.log"));
  home)

let use_warm_home dir =
  let link rel =
    let from = Filename.concat (Lazy.force warm_home) rel and at = Filename.concat dir rel in
    if Sys.file_exists from && not (Sys.file_exists at) then begin
      ignore (Sys.command ("mkdir -p " ^ Filename.quote (Filename.dirname at)));
      Unix.symlink from at
    end in
  link ".cache/march";
  link ".march/cache"

(* The variables every run here has.  TMPDIR is the scratch directory's own,
   so what a run leaves behind can be seen. *)
let environment ~dir ~mode ~env =
  let tmp = Filename.concat dir "tmp" in
  if not (Sys.file_exists tmp) then Unix.mkdir tmp 0o755;
  use_warm_home dir;
  Printf.sprintf
    "env -u MARCH_UNITS -u MARCH_PROOF_OVERLAP_TEST HOME=%s TMPDIR=%s MARCH_LIB_PATH=%s MARCH_PROOF_OVERLAP=%s %s"
    (Filename.quote dir) (Filename.quote tmp) (Filename.quote (Filename.concat dir "lib")) mode env

let run_march ?(env = "") ~mode ~dir args =
  let o = Filename.concat dir "run.stdout" and e = Filename.concat dir "run.stderr" in
  let rc = Sys.command (Printf.sprintf "cd %s && %s %s %s > %s 2> %s < /dev/null"
      (Filename.quote dir) (environment ~dir ~mode ~env) (Filename.quote compiler_exe) args
      (Filename.quote o) (Filename.quote e)) in
  { rc; out = read_file o; err = read_file e }

let check_outcome what (a : outcome) (b : outcome) =
  Alcotest.(check int) (what ^ ": exit status") a.rc b.rc;
  Alcotest.(check string) (what ^ ": stdout") a.out b.out;
  Alcotest.(check string) (what ^ ": stderr") a.err b.err

let tmp_leftovers dir = Array.to_list (Sys.readdir (Filename.concat dir "tmp"))

let no_leftovers what dir =
  Alcotest.(check (list string)) (what ^ ": nothing is left in TMPDIR") [] (tmp_leftovers dir);
  Alcotest.(check (list string)) (what ^ ": no temporary file beside the source") []
    (Array.to_list (Sys.readdir dir) |> List.filter (fun f -> contains f ".tmp."))

(* Every path under [root], with its contents, for a before/after check. *)
let snapshot root =
  let rec go acc p =
    if Sys.is_directory p then
      Array.fold_left (fun acc f -> go acc (Filename.concat p f)) acc
        (let a = Sys.readdir p in Array.sort compare a; a)
    else (p, Digest.to_hex (Digest.file p)) :: acc in
  if Sys.file_exists root then List.rev (go [] root) else []

(* The overlapped run did overlap: under --timings the child stamps the end
   of the proofs, which a build that proves first does not. *)
let overlapped err = contains err "  proofs\n"

let test_it_overlaps () =
  with_scratch @@ fun dir ->
  write_prog dir good;
  let on = run_march ~mode:"1" ~dir "--compile --timings -o a prog.march" in
  Alcotest.(check int) ("builds:\n" ^ on.err) 0 on.rc;
  Alcotest.(check bool) ("overlapped:\n" ^ on.err) true (overlapped on.err);
  write_prog dir (good ^ "-- edited\n");
  let off = run_march ~mode:"0" ~dir "--compile --timings -o a prog.march" in
  Alcotest.(check bool) "MARCH_PROOF_OVERLAP=0 does not" false (overlapped off.err);
  (* A program with an error already runs as before: there is nothing to
     overlap with. *)
  write_prog dir "mod Prog do\n  fn main() : Int do \"s\" end\nend\n";
  let ill = run_march ~mode:"1" ~dir "--compile --timings -o a prog.march" in
  Alcotest.(check int) "an ill-typed program is rejected" 1 ill.rc;
  Alcotest.(check bool) "without a proof child" false (overlapped ill.err)

(* Build [src] in a fresh directory of the same name each time, so that paths
   in the text and the IR agree. *)
let build ?env ~mode ?(flags = "") src =
  with_scratch @@ fun scratch ->
  let dir = Filename.concat (Filename.dirname scratch)
      (Printf.sprintf "march_overlap.%d" (Unix.getpid ())) in
  rm_rf dir;
  Unix.mkdir dir 0o755;
  Fun.protect ~finally:(fun () -> rm_rf dir) @@ fun () ->
  write_prog dir src;
  let r = run_march ?env ~mode ~dir ("--compile " ^ flags ^ " -o prog.bin prog.march") in
  no_leftovers ("MARCH_PROOF_OVERLAP=" ^ mode) dir;
  (* Not the binary's bytes: they hold the name of the temporary IR file, which
     has the compiler's process id in it, so no two builds agree. *)
  let says =
    if not (Sys.file_exists (Filename.concat dir "prog.bin")) then "no output"
    else if contains flags "js" then read_file (Filename.concat dir "prog.bin")
    else let (rc, out, _) = run ~dir "prog.bin" in Printf.sprintf "exit %d: %s" rc out in
  (r, says, read_file (Filename.concat dir "prog.ll"))

let answers = [ "answers", "" ]
let any_child = answers @ [ "dies", "MARCH_PROOF_OVERLAP_TEST=die";
                            "cannot start", "MARCH_PROOF_OVERLAP_TEST=nofork" ]

let same_as_serial ?flags ?(children = answers) ~rc ~says ~not_says src () =
  let (off, off_bin, off_ll) = build ~mode:"0" ?flags src in
  Alcotest.(check int) ("exit status of a build that proves first:\n" ^ off.err) rc off.rc;
  List.iter (fun s -> Alcotest.(check bool) ("says " ^ s ^ ":\n" ^ off.err) true (contains off.err s)) says;
  List.iter (fun s -> Alcotest.(check bool) ("does not say " ^ s) false (contains off.err s)) not_says;
  List.iter (fun (what, env) ->
      let what = "the child " ^ what in
      let (on, on_bin, on_ll) = build ~env ~mode:"1" ?flags src in
      check_outcome what off on;
      Alcotest.(check string) (what ^ ": what the program does") off_bin on_bin;
      Alcotest.(check bool) (what ^ ": the same IR") true (off_ll = on_ll))
    children

(* This process failing with a status of its own while the proofs run. *)
let test_exit_waits () =
  let (off, _, _) = build ~mode:"0" bad in
  let (on, _, _) = build ~env:"MARCH_PROOF_OVERLAP_TEST=exit:3" ~mode:"1" bad in
  check_outcome "the proofs reject: their text and status" off on;
  let (on, _, _) = build ~env:"MARCH_PROOF_OVERLAP_TEST=exit:3" ~mode:"1" good in
  Alcotest.(check int) "the proofs accept: the other failure's status" 3 on.rc;
  Alcotest.(check bool) "after the warnings" true (contains on.err "deprecated");
  Alcotest.(check bool) "and its text" true (contains on.err "the back end failed")

(* A proof failing once everything but the link is done. *)
let test_late_failure () =
  with_scratch @@ fun dir ->
  project dir ~entry:(split ());
  let units = "MARCH_UNITS=2" in
  let first = run_march ~env:units ~mode:"1" ~dir "--compile -o first prog.march" in
  Alcotest.(check int) ("the good program builds:\n" ^ first.err) 0 first.rc;
  Alcotest.(check bool) "it is split" true (List.length (unit_files dir) >= 2);
  let ir () = List.map (fun f -> (f, read_file f)) (unit_files dir) in
  let ir0 = ir () in
  let artifacts () =
    snapshot (Filename.concat dir ".march/cas/artifacts-v2") in
  let a0 = artifacts () in
  Alcotest.(check bool) "the good build is cached" true (a0 <> []);
  write_prog dir (split ~arg:"0" ());
  (* One unit fewer than the build before it left, so that build's extra
     IR file is one this build would remove. *)
  let late = run_march ~mode:"1" ~dir
      ~env:"MARCH_UNITS=1 MARCH_PROOF_OVERLAP_TEST=sleep:4"
      "--compile -o new/late prog.march" in
  Alcotest.(check int) ("the bad program is rejected:\n" ^ late.err) 1 late.rc;
  Alcotest.(check bool) "with the proof's message" true (contains late.err "refinement violation");
  Alcotest.(check bool) "and says nothing of compiling" false (contains late.err "compiled ");
  let late2 = run_march ~mode:"1" ~dir ~env:(units ^ " MARCH_PROOF_OVERLAP_TEST=sleep:4")
      "--compile -o late prog.march" in
  Alcotest.(check int) "again, with units" 1 late2.rc;
  Alcotest.(check bool) "no output" false (Sys.file_exists (Filename.concat dir "late"));
  Alcotest.(check bool) "no output directory" false (Sys.file_exists (Filename.concat dir "new"));
  Alcotest.(check bool) "the last build's IR is as it was" true (ir0 = ir ());
  Alcotest.(check bool) "no artifact was stored" true (a0 = artifacts ());
  no_leftovers "a late failure" dir;
  (* And nothing it did store makes the next build accept the program. *)
  let again = run_march ~env:units ~mode:"1" ~dir "--compile -o late prog.march" in
  Alcotest.(check int) "still rejected" 1 again.rc

let test_no_side_files () =
  with_scratch @@ fun dir ->
  write_prog dir {|mod Prog do
  fn safe_div(a : Int, b : {Int | _ != 0}) : Int do a / b end
  protocol Ping do
    Client -> Server : Int
    Server -> Client : Int
  end
  test "divides" do
    assert (safe_div(10, 0) == 0)
  end
end
|};
  let r = run_march ~mode:"1" ~dir ~env:"MARCH_PROOF_OVERLAP_TEST=sleep:3"
      "--compile --test --test-facts -o t prog.march" in
  Alcotest.(check int) ("rejected:\n" ^ r.err) 1 r.rc;
  Alcotest.(check bool) "by the proofs" true (contains r.err "refinement violation");
  Alcotest.(check bool) "no .testfacts" false (Sys.file_exists (Filename.concat dir "t.testfacts"));
  let r = run_march ~mode:"1" ~dir ~env:"MARCH_PROOF_OVERLAP_TEST=sleep:3"
      "--compile --test --emit-protocols protos -o t prog.march" in
  Alcotest.(check int) "rejected with --emit-protocols" 1 r.rc;
  Alcotest.(check bool) "no protocol file" false (Sys.file_exists (Filename.concat dir "protos"))

(* ── Cancelling ─────────────────────────────────────────────────────── *)

let alive pid = match Unix.kill pid 0 with
  | () -> true
  | exception Unix.Unix_error _ -> false

let rec wait_for ?(tries = 1200) what f =
  if f () then ()
  else if tries = 0 then Alcotest.failf "timed out waiting for %s" what
  else (Unix.sleepf 0.05; wait_for ~tries:(tries - 1) what f)

let real_path_of cmd =
  let ic = Unix.open_process_in ("command -v " ^ cmd) in
  let p = try input_line ic with End_of_file -> "" in
  ignore (Unix.close_process_in ic);
  p

let script path text = write_file path ("#!/bin/sh\n" ^ text); Unix.chmod path 0o755

(* A z3 and a clang that never finish.  Each writes its process id first. *)
let test_cancel () =
  with_scratch @@ fun dir ->
  project dir ~entry:(split ());
  let first = run_march ~env:"MARCH_UNITS=2" ~mode:"1" ~dir "--compile -o first prog.march" in
  Alcotest.(check int) ("builds:\n" ^ first.err) 0 first.rc;
  let ir () = List.map (fun f -> (f, read_file f)) (unit_files dir) in
  let ir0 = ir () in
  let bin = Filename.concat dir "bin" in
  Unix.mkdir bin 0o755;
  let pid_file n = Filename.concat dir (n ^ ".pid") in
  script (Filename.concat bin "z3") (Printf.sprintf
    "case \"$1\" in --version) echo 'Z3 version %s - 64 bit'; exit 0;; esac\n\
     echo $$ > %s\nexec sleep 300\n"
    March_refine.Z3_pin.version (Filename.quote (pid_file "z3")));
  script (Filename.concat bin "clang") (Printf.sprintf
    "for a in \"$@\"; do case \"$a\" in *.u1.tmp.o|*.ll) echo $$ > %s; exec sleep 300;; esac; done\n\
     exec %s \"$@\"\n" (Filename.quote (pid_file "clang")) (Filename.quote (real_path_of "clang")));
  let cancel (signal, code) =
  List.iter (fun n -> if Sys.file_exists (pid_file n) then Sys.remove (pid_file n)) [ "z3"; "clang" ];
  (* A call z3 has to answer (a literal argument needs no solver), and other
     code than the first build's, or the post-TIR cache answers before clang. *)
  write_prog dir (split ~arg:"3" ~extra:"  fn twice(n : {Int | _ > 7}) : Int do safe_div(100, n * n + 1) end\n" ());
  let log = Unix.openfile (Filename.concat dir "cancel.log")
      [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
  let pid = Unix.create_process "/bin/sh"
      [| "/bin/sh"; "-c";
         Printf.sprintf "cd %s && exec %s %s --compile -o cancelled prog.march"
           (Filename.quote dir)
           (environment ~dir ~mode:"1"
              ~env:(Printf.sprintf "MARCH_UNITS=2 MARCH_NO_OBJECT_STORE=1 PATH=%s MARCH_Z3=%s"
                      (Filename.quote (bin ^ ":" ^ Sys.getenv "PATH"))
                      (Filename.quote (Filename.concat bin "z3"))))
           (Filename.quote compiler_exe) |] Unix.stdin log log in
  Unix.close log;
  let started n = Sys.file_exists (pid_file n) && String.trim (read_file (pid_file n)) <> "" in
  wait_for "z3 and clang to start" (fun () -> started "z3" && started "clang");
  Unix.kill pid signal;
  let _, status = Unix.waitpid [] pid in
  Alcotest.(check bool) "it exits as an interrupted build does" true (status = Unix.WEXITED code);
  List.iter (fun n ->
      let p = int_of_string (String.trim (read_file (pid_file n))) in
      (* Reaped by init, so give that a moment. *)
      wait_for ~tries:100 (n ^ " to be gone") (fun () -> not (alive p))) [ "z3"; "clang" ];
  let ps = Filename.concat dir "ps.txt" in
  let ours () =
    ignore (Sys.command (Printf.sprintf "ps -axo pid=,args= > %s" (Filename.quote ps)));
    String.split_on_char '\n' (read_file ps)
    |> List.filter (fun l -> contains l (Filename.basename compiler_exe) && contains l "-o cancelled") in
  wait_for ~tries:100 "every march process to be gone" (fun () -> ours () = []);
  Alcotest.(check bool) "no output" false (Sys.file_exists (Filename.concat dir "cancelled"));
  Alcotest.(check bool) "the last build's IR is as it was" true (ir0 = ir ());
  no_leftovers "a cancelled build" dir in
  List.iter cancel [ Sys.sigterm, 143; Sys.sigint, 130 ]

(* ── Readers of proof results ───────────────────────────────────────── *)

(* [inc]'s body is what lets the call be proved, so its logic hash is in the
   manifest and in its slot hash. *)
let reflected = {|mod Main do
  needs IO.Console
  fn inc(n : Int) : Int do n + 1 end
  fn need_big(n : {Int | _ > 1}) : Int do n end
  fn main() needs IO.Console do
    println("${need_big(inc(1))}")
  end
end
|}

let test_hot_reload_manifest () =
  List.iter (fun flags ->
      let manifest mode =
        with_scratch @@ fun dir ->
        write_file (Filename.concat dir "m.march") reflected;
        let r = run_march ~mode ~dir (Printf.sprintf "--compile --timings %s -o m.out m.march" flags) in
        Alcotest.(check int) (Printf.sprintf "%s builds:\n%s" flags r.err) 0 r.rc;
        Alcotest.(check bool) (flags ^ ": does not overlap") false (overlapped r.err);
        read_file (Filename.concat dir "m.out.hcr_manifest") in
      let off = manifest "0" in
      Alcotest.(check bool) (flags ^ ": the manifest names the unfolded body:\n" ^ off) true
        (contains off " logic=");
      Alcotest.(check string) (flags ^ ": the same manifest") off (manifest "1"))
    [ "--hot-reload Main"; "--hot-reload Main --compile-so" ]

let test_replay () =
  let texts mode =
    with_scratch @@ fun dir ->
    write_prog dir good;
    let first = run_march ~mode ~dir "--compile -o p prog.march" in
    let second = run_march ~mode ~dir "--compile -o p prog.march" in
    (* Another comment: the source key misses and the post-TIR key hits. *)
    write_prog dir (good ^ "-- a comment\n");
    let third = run_march ~mode ~dir "--compile -o p prog.march" in
    let fourth = run_march ~mode ~dir "--compile -o p prog.march" in
    [ first; second; third; fourth ] in
  let off = texts "0" and on = texts "1" in
  Alcotest.(check bool) "there is a diagnostic to replay" true
    (contains (List.nth off 1).err "deprecated");
  Alcotest.(check bool) "from the cache" true (contains (List.nth off 1).err "(cached)");
  List.iteri (fun i (a, b) -> check_outcome (Printf.sprintf "build %d" (i + 1)) a b)
    (List.combine off on)

(* `march check`: what is judged on lowered code is the parent's. *)
let test_check () =
  List.iter (fun (what, src, rc, says, not_says) ->
      with_scratch @@ fun dir ->
      write_prog dir src;
      let check mode env = run_march ~mode ~env ~dir "check prog.march" in
      let off = check "0" "" in
      Alcotest.(check int) (Printf.sprintf "%s:\n%s" what off.err) rc off.rc;
      List.iter (fun s -> Alcotest.(check bool) (what ^ " says " ^ s ^ ":\n" ^ off.err) true (contains off.err s)) says;
      List.iter (fun s -> Alcotest.(check bool) (what ^ " does not say " ^ s) false (contains off.err s)) not_says;
      let trace = Filename.concat dir "traced" in
      check_outcome what off (check "1" ("MARCH_PROOF_OVERLAP_TEST=trace:" ^ Filename.quote trace));
      Alcotest.(check bool) (what ^ ": it overlapped") true (Sys.file_exists trace);
      check_outcome (what ^ ", the child dies") off (check "1" "MARCH_PROOF_OVERLAP_TEST=die");
      no_leftovers what dir)
    [ "accepted", good, 0, [ "deprecated" ], [];
      "rejected by the proofs", bad, 1, [ "refinement violation" ], [];
      "rejected on lowered code", bad_later, 1, [ "make_pair"; "deprecated" ], [ "refinement violation" ];
      "rejected by both", bad_both, 1, [ "refinement violation" ], [ "make_pair" ] ]

let group = [
  Alcotest.test_case "MARCH_PROOF_OVERLAP=1 overlaps, =0 does not, an error already found does not" `Quick
    test_it_overlaps;
  Alcotest.test_case "an accepted program: same text and IR, and it runs" `Quick
    (same_as_serial ~children:any_child ~rc:0 ~says:[ "deprecated"; "compiled prog.bin" ] ~not_says:[] good);
  Alcotest.test_case "a program the proofs reject: same text" `Quick
    (same_as_serial ~rc:1 ~says:[ "refinement violation" ] ~not_says:[ "compiled" ] bad);
  Alcotest.test_case "a program the back end rejects: warnings, then its error" `Quick
    (same_as_serial ~rc:1 ~says:[ "deprecated"; "make_pair" ] ~not_says:[ "refinement violation" ] bad_later);
  Alcotest.test_case "a program both reject: the proofs' text only" `Quick
    (same_as_serial ~children:any_child ~rc:1 ~says:[ "refinement violation" ] ~not_says:[ "make_pair" ] bad_both);
  Alcotest.test_case "the JS target: same text and output" `Quick
    (same_as_serial ~flags:"--target js" ~rc:0 ~says:[ "compiled" ] ~not_says:[] good);
  Alcotest.test_case "the JS target, rejected by the proofs" `Quick
    (same_as_serial ~flags:"--target js" ~rc:1 ~says:[ "refinement violation" ] ~not_says:[ "compiled" ] bad);
  Alcotest.test_case "an exit while the proofs run waits for them" `Quick test_exit_waits;
  Alcotest.test_case "a proof that fails last leaves nothing behind" `Quick test_late_failure;
  Alcotest.test_case "nor side files" `Quick test_no_side_files;
  Alcotest.test_case "SIGTERM and SIGINT stop the proofs, z3 and clang" `Quick test_cancel;
  Alcotest.test_case "hot-reload builds do not overlap, and their manifest is the same" `Quick
    test_hot_reload_manifest;
  Alcotest.test_case "a cached build replays the same text" `Quick test_replay;
  Alcotest.test_case "march check: the same text and status" `Quick test_check;
]

(* Without z3 nothing overlaps (an unhealthy solver runs as before), and the
   programs above are not proved either way. *)
let tests =
  match March_refine.Solver.health () with
  | March_refine.Solver.Healthy _ -> group
  | _ -> [ Alcotest.test_case "needs the pinned z3" `Quick (fun () -> Alcotest.skip ()) ]
