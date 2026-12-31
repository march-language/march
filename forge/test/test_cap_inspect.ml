(* forge cap inspect gate logic (design §5.2, plan Task 6).

   The gate must be fail-closed: anything less than full coverage fails
   unless explicitly allowed, and --allow-foreign covers exactly the
   foreign-code case, never stripped/unstripped limitations. *)

open March_forge

(* A current-compiler binary carries markers for the caps it holds; [markers]
   defaults to [caps] so fixtures model that.  Pass ~markers:[] explicitly to
   model a pre-marker or non-March binary. *)
let mk ?(caps = []) ?markers ?(rt_symbols = []) ?(attribution = []) ?(declarations = [])
    ?(build = Cap_binary.Dead_stripped) () =
  let markers = match markers with Some m -> m | None -> caps in
  { Cap_binary.caps; markers; attribution; declarations; rt_symbols; build; manifest = None }

let test_deny_uses_lattice_subsumption () =
  let t = mk ~caps:[ "IO.FileRead" ] () in
  let vs =
    Cmd_cap.gate_violations ~deny:[ "IO" ] ~allow_only:None
      ~allow_foreign:false t
  in
  Alcotest.(check bool) "--deny IO rejects IO.FileRead via the lattice" true
    (vs <> [])

let test_allow_only_rejects_outside_set () =
  let t = mk ~caps:[ "IO.Console"; "IO.FileRead" ] () in
  let vs =
    Cmd_cap.gate_violations ~deny:[]
      ~allow_only:(Some [ "IO.Console" ]) ~allow_foreign:false t
  in
  Alcotest.(check bool) "IO.FileRead outside --allow-only fails" true (vs <> []);
  let vs_ok =
    Cmd_cap.gate_violations ~deny:[]
      ~allow_only:(Some [ "IO.Console"; "IO.FileSystem" ]) ~allow_foreign:false
      (mk ~caps:[ "IO.Console"; "IO.FileRead" ] ())
  in
  (* IO.FileSystem subsumes IO.FileRead — allow-only works through the lattice
     in the permissive direction too. *)
  Alcotest.(check (list string)) "subsuming allow passes" [] vs_ok

let test_gate_fails_closed_on_reduced_coverage () =
  (* No deny/allow flags at all: reduced coverage still fails.  Stripping is
     an evasion, not a degradation (design §5.2). *)
  let stripped = mk ~build:Cap_binary.Symbols_removed () in
  Alcotest.(check bool) "symbols-removed fails" true
    (Cmd_cap.gate_violations ~deny:[] ~allow_only:None ~allow_foreign:false
       stripped
    <> []);
  let unstripped = mk ~build:Cap_binary.Unstripped () in
  Alcotest.(check bool) "unstripped fails" true
    (Cmd_cap.gate_violations ~deny:[] ~allow_only:None ~allow_foreign:false
       unstripped
    <> [])

let test_allow_foreign_covers_only_ffi () =
  let ffi = mk ~caps:[ "IO.Console"; "IO.Foreign" ] () in
  Alcotest.(check bool) "foreign code fails without --allow-foreign" true
    (Cmd_cap.gate_violations ~deny:[] ~allow_only:None ~allow_foreign:false ffi
    <> []);
  Alcotest.(check (list string)) "foreign code passes with --allow-foreign" []
    (Cmd_cap.gate_violations ~deny:[] ~allow_only:None ~allow_foreign:true ffi);
  (* --allow-foreign must NOT excuse a stripped binary. *)
  let stripped = mk ~build:Cap_binary.Symbols_removed () in
  Alcotest.(check bool) "--allow-foreign does not excuse stripping" true
    (Cmd_cap.gate_violations ~deny:[] ~allow_only:None ~allow_foreign:true
       stripped
    <> [])

let test_foreign_is_not_gated_as_a_cap () =
  (* IO.Foreign is a scope limitation, not a capability row: --deny IO must
     not double-report it as a denied capability (the coverage check already
     covers it). *)
  let ffi = mk ~caps:[ "IO.Foreign" ] () in
  let vs =
    Cmd_cap.gate_violations ~deny:[ "IO" ] ~allow_only:None
      ~allow_foreign:true ffi
  in
  Alcotest.(check (list string)) "no denied-capability violation for IO.Foreign"
    [] vs

let test_symbols_alone_never_certify () =
  (* Regression: a real forgepm hot-reload .so carrying 79 of 82 cap symbols
     and NO markers reported coverage:full — maximum false assurance on an
     artifact whose symbol set says nothing about usage.  Without markers,
     coverage must never be full, and the gate must fail closed. *)
  let no_markers = mk ~caps:[ "IO.Console" ] ~markers:[] () in
  Alcotest.(check bool) "gate fails closed without markers" true
    (Cmd_cap.gate_violations ~deny:[] ~allow_only:None ~allow_foreign:false
       no_markers
    <> []);
  Alcotest.(check bool) "--allow-foreign does not excuse missing markers" true
    (Cmd_cap.gate_violations ~deny:[] ~allow_only:None ~allow_foreign:true
       no_markers
    <> [])

let tests =
  [
    Alcotest.test_case "symbols alone never certify full coverage" `Quick
      test_symbols_alone_never_certify;
    Alcotest.test_case "deny uses lattice subsumption" `Quick
      test_deny_uses_lattice_subsumption;
    Alcotest.test_case "allow-only rejects outside set" `Quick
      test_allow_only_rejects_outside_set;
    Alcotest.test_case "gate fails closed on reduced coverage" `Quick
      test_gate_fails_closed_on_reduced_coverage;
    Alcotest.test_case "allow-foreign covers only FFI" `Quick
      test_allow_foreign_covers_only_ffi;
    Alcotest.test_case "IO.Foreign is not gated as a capability" `Quick
      test_foreign_is_not_gated_as_a_cap;
  ]

let test_ceiling_violation_read_from_the_artifact () =
  (* The supply-chain case, re-checked from a binary we did not build: Dep
     declared only IO.Console but its emitted code reads files. *)
  let t =
    mk ~caps:[ "IO.Console"; "IO.FileRead" ]
      ~attribution:[ ("IO.Console", "App"); ("IO.FileRead", "Dep") ]
      ~declarations:[ ("IO.Console", "App"); ("IO.Console", "Dep") ]
      ()
  in
  Alcotest.(check int) "Dep exceeds its declaration" 1
    (List.length (Cmd_cap.ceiling_violations t));
  (* And a binary whose modules stay inside their declarations is clean —
     without this the test cannot tell a working check from one that always
     fires. *)
  let ok =
    mk ~caps:[ "IO.Console"; "IO.FileRead" ]
      ~attribution:[ ("IO.Console", "App"); ("IO.FileRead", "Dep") ]
      ~declarations:
        [ ("IO.Console", "App"); ("IO.Console", "Dep");
          ("IO.FileRead", "Dep") ]
      ()
  in
  Alcotest.(check (list string)) "declared program is clean" []
    (List.map March_caps.Cap_ceiling.describe (Cmd_cap.ceiling_violations ok))

(* `forge cap coverage` said 0% for every project: it left the test files out,
   and looked for `load` where a test calls `P.load`. *)
let test_coverage_reaches_through_modules () =
  let parse name src =
    let m = March_parser.Parse.module_of_lexbuf (Lexing.from_string src) in
    (name, March_caps.Cap_scan.entries ~name:m.March_ast.Ast.mod_name.txt m.March_ast.Ast.mod_decls) in
  let files =
    [ parse "lib/files.march"
        "mod Files do\n  needs IO.FileRead\n  fn load(p : String) : String do inner(p) end\n  pfn inner(p : String) : String do p end\nend\n";
      parse "lib/net.march" "mod Net do\n  needs IO.Network\n  fn get(u : String) : String do u end\nend\n";
      parse "lib/time.march" "mod Deep.Time do\n  needs IO.Clock\n  fn now() : Int do 1 end\nend\n";
      parse "lib/app.march" "mod App do\n  use Files.*\n  fn start(p : String) : String do load(p) end\nend\n";
      parse "test/test_app.march"
        "mod TestApp do\n  needs IO.Process\n  alias Deep.Time, as: T\n  test \"starts\" do assert App.start(\"x\") == \"x\" end\n\n  describe \"time\" do\n    test \"now\" do assert T.now() == 1 end\n  end\n\n  test \"nothing\" do assert true end\nend\n" ] in
  Alcotest.(check (list (pair string (list string)))) "the tests that reach each capability"
    [ ("IO.Clock", [ "now" ]); ("IO.FileRead", [ "starts" ]); ("IO.Network", []) ]
    (Cmd_cap.capability_tests files)

let tests =
  tests
  @ [
      Alcotest.test_case "ceiling violation read from the artifact" `Quick
        test_ceiling_violation_read_from_the_artifact;
      Alcotest.test_case "coverage reaches capabilities through modules" `Quick
        test_coverage_reaches_through_modules;
    ]

let () = Alcotest.run "cap_audit" [ ("cap_audit", tests) ]
