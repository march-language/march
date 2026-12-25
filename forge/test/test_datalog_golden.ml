(* The Datalog engine (stdlib/datalog.march) against a recorded transcript.

   The engine was written twice: first in OCaml, then in March.  While both
   existed, a test ran generated scenarios through each and compared the two
   transcripts line by line.  The OCaml engine is gone.  What it printed on
   those scenarios is kept in datalog/transcript.expected, and the March
   program that runs the scenarios is kept in datalog/driver.march.  This
   test compiles and runs the driver and compares.

   Covered: parsing and printing, every static check, evaluation with
   negation, arithmetic and lattices, add and retract (both the incremental
   path and the re-evaluating one), every recorded derivation, queries, the
   order `facts` returns, and the demand rewrite (the rewritten rules, and
   what they derive).

   Not pinned: which proof `explain` picks.  The driver checks that every
   fact that holds has one (`proofs: ok`).

   After an intentional change to what the engine prints, run by hand

     UPDATE_DATALOG_GOLDEN=1 MARCH_TEST_DATALOG_DIR=$PWD/forge/test/datalog ... test_datalog_golden.exe -e

   and review `git diff forge/test/datalog/transcript.expected`: the diff is
   the review.  A new scenario is a new call at the end of `main` in
   driver.march. *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf "test_datalog_golden: %s is not set. The dune rule must pass it (see forge/test/dune).\n" env_var;
    exit 2
  | Some rel -> if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel

let read path = In_channel.with_open_bin path In_channel.input_all
let golden_dir () = resolve "MARCH_TEST_DATALOG_DIR"
let lines_of text = String.split_on_char '\n' (String.trim text)
let expected () = lines_of (read (Filename.concat (golden_dir ()) "transcript.expected"))

let run_march () =
  let march = resolve "MARCH_TEST_BIN" in
  Unix.putenv "MARCH_RUNTIME_DIR" (resolve "MARCH_TEST_RUNTIME_DIR");
  Unix.putenv "MARCH_STDLIB" (resolve "MARCH_TEST_STDLIB_DIR");
  let driver = Filename.concat (golden_dir ()) "driver.march" in
  let dir = Filename.temp_dir "datalog_golden" "" in
  Unix.putenv "HOME" dir;
  let file name = Filename.concat dir name in
  let sh fmt = Printf.ksprintf (fun cmd -> Sys.command (Printf.sprintf "cd %s && %s" (Filename.quote dir) cmd)) fmt in
  ignore (sh "cp %s datalog_port.march" (Filename.quote driver));
  let status = sh "%s --compile -o port_bin datalog_port.march > compile.txt 2>&1" (Filename.quote march) in
  if status <> 0 then Alcotest.failf "the driver did not compile:\n%s" (read (file "compile.txt"));
  let status = sh "./port_bin > out.txt 2> err.txt" in
  if status <> 0 then Alcotest.failf "the driver exited with %d:\n%s" status (read (file "err.txt"));
  let out = read (file "out.txt") in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  out

let test_transcript () =
  let out = run_march () in
  if Sys.getenv_opt "UPDATE_DATALOG_GOLDEN" = Some "1" then
    Out_channel.with_open_bin (Filename.concat (golden_dir ()) "transcript.expected") (fun oc -> output_string oc out)
  else begin
    let want = expected () and got = lines_of out in
    let rec first_difference i = function
      | w :: ws, g :: gs -> if String.equal w g then first_difference (i + 1) (ws, gs) else Some (i, w, g)
      | [], [] -> None
      | w :: _, [] -> Some (i, w, "(no more lines)")
      | [], g :: _ -> Some (i, "(no more lines)", g)
    in
    match first_difference 0 (want, got) with
    | None -> ()
    | Some (i, w, g) ->
      let header =
        let rec back j =
          if j < 0 then "?"
          else if String.length (List.nth want j) > 1 && String.sub (List.nth want j) 0 2 = "==" then List.nth want j
          else back (j - 1)
        in
        back (min i (List.length want - 1))
      in
      Alcotest.failf "the transcript changed at line %d of %d (scenario `%s`)\n  recorded: %s\n  now:      %s" (i + 1)
        (List.length want) header w g
  end

(* `march --check` exits 0 with a warning for a lemma it could not prove, so
   the check is on the text of the output. *)
let check_lemmas ~what ~source ~floor =
  let march = resolve "MARCH_TEST_BIN" in
  Unix.putenv "MARCH_STDLIB" (resolve "MARCH_TEST_STDLIB_DIR");
  let dir = Filename.temp_dir "datalog_lemmas" "" in
  let out = Filename.concat dir "out.txt" in
  let status =
    Sys.command
      (Printf.sprintf "cd %s && HOME=%s %s --check %s > %s 2>&1" (Filename.quote dir) (Filename.quote dir) (Filename.quote march)
         (Filename.quote source) (Filename.quote out))
  in
  let text = read out in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  let count needle hay =
    let n = String.length needle and m = String.length hay in
    let rec go i acc = if i + n > m then acc else go (i + 1) (if String.sub hay i n = needle then acc + 1 else acc) in
    go 0 0
  in
  if count "solver_unavailable" text > 0 then
    Alcotest.fail "z3 was not found, so no lemma was checked: put z3 on PATH or set MARCH_Z3";
  List.iter
    (fun bad -> if count bad text > 0 then Alcotest.failf "%s: `%s`\n%s" what bad text)
    [ "lemma_unproved"; "refinement_violated"; "refinement_unchecked" ];
  if status <> 0 then Alcotest.failf "march --check %s exited with %d:\n%s" what status text;
  let stated = count "@[lemma]" (read source) in
  if stated < floor then Alcotest.failf "%s states %d lemmas; it stated %d when this test was written" what stated floor

(* stdlib/datalog.march states laws of `int_join`, `order` and its builders
   about the functions the engine runs. *)
let test_engine_lemmas () =
  check_lemmas ~what:"stdlib/datalog.march" ~source:(Filename.concat (resolve "MARCH_TEST_STDLIB_DIR") "datalog.march") ~floor:20

(* datalog/theory.march states the laws of whole relations (joins of lattice
   columns, semi-naive evaluation, rounds) about a model of the stores. *)
let test_theory_lemmas () =
  check_lemmas ~what:"forge/test/datalog/theory.march" ~source:(Filename.concat (golden_dir ()) "theory.march") ~floor:23

(* The transcript must be worth comparing: every kind of line is present,
   and both an accepted and a rejected program were seen. *)
let test_transcript_has_content () =
  let want = expected () in
  let starts prefix l = String.length l >= String.length prefix && String.sub l 0 (String.length prefix) = prefix in
  let count prefix = List.length (List.filter (starts prefix) want) in
  List.iter
    (fun (prefix, at_least) ->
      if count prefix < at_least then Alcotest.failf "only %d `%s` lines, expected at least %d" (count prefix) prefix at_least)
    [ ("== static", 30); ("== steps", 24); ("== demand", 30); ("error: ", 15); ("add ", 40); ("retract ", 40);
      ("derivations: ", 60); ("query ", 100); ("asks: ", 30); ("ordered: ", 50) ];
  let nonempty prefix = List.exists (fun l -> String.length l > String.length prefix + 4 && starts prefix l) want in
  List.iter (fun p -> if not (nonempty p) then Alcotest.failf "every `%s` line is empty" p) [ "facts: "; "ordered: "; "derivations: "; "demand: "; "full: " ];
  (* One call in the driver per scenario in the transcript. *)
  let driver = read (Filename.concat (golden_dir ()) "driver.march") in
  let calls =
    List.length
      (List.filter
         (fun l ->
           let l = String.trim l in
           starts "static_case(" l || starts "steps_case(" l || starts "demand_case(" l)
         (String.split_on_char '\n' driver))
  in
  let scenarios = count "== " in
  if calls <> scenarios then Alcotest.failf "the driver makes %d calls and the transcript has %d scenarios" calls scenarios

let () =
  Alcotest.run "datalog_golden"
    [ ( "golden",
        [ Alcotest.test_case "the transcript covers every kind of line" `Quick test_transcript_has_content;
          Alcotest.test_case "the engine prints the recorded transcript" `Slow test_transcript;
          Alcotest.test_case "the engine's lemmas are proved" `Slow test_engine_lemmas;
          Alcotest.test_case "the model's lemmas are proved" `Slow test_theory_lemmas ] ) ]
