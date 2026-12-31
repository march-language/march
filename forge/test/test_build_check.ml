(** Tests for lib-aware [forge build] and [forge check].

    Each test scaffolds a real project on disk, writes known-good or
    known-broken .march files into its lib/, invokes the library helpers
    directly, and asserts on the result.

    These tests shell out to the real [march] binary via [march --check],
    so [march] must be on PATH when the suite runs. *)

open March_forge

(* ------------------------------------------------------------------ helpers *)

(** Point the whole suite at the JUST-BUILT compiler instead of whatever
    [march] happens to be on the ambient PATH (or, via the [~/.march/current]
    global toolchain symlink, an installed release). The dune rule sets
    [MARCH_TEST_BIN] to [%{bin:march}] and guarantees it is built; we symlink
    it as [march] into a fresh bin/ prepended to PATH, and repoint MARCH_HOME
    at an empty dir so [Toolchain.path_prefix] resolves no global toolchain and
    the bare [march] in [Cmd_build.check_all] hits our symlink.

    This makes the suite hermetic and host-independent, which is the exact fix
    for its CI/local divergence: CI (a fresh checkout with no [.march-version]
    pin, no [~/.march/current], and no [march] on PATH) resolved to a bare
    [march] that did not exist, so EVERY subprocess failed identically as
    "typecheck failed" — success-expecting cases all failed and Error-expecting
    cases trivially passed. Locally the same suite silently exercised the
    installed release via the global symlink, not the build under test. *)
let setup_hermetic_march () =
  match Sys.getenv_opt "MARCH_TEST_BIN" with
  | None | Some "" ->
    prerr_endline
      "test_build_check: MARCH_TEST_BIN is not set. The dune rule must pass the \
       built compiler (see forge/test/dune) — refusing to fall back to an \
       ambient PATH `march`, which would not exercise this build.";
    exit 2
  | Some rel ->
    let abs =
      if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel
    in
    if not (Sys.file_exists abs) then begin
      Printf.eprintf "test_build_check: MARCH_TEST_BIN %s does not exist\n" abs;
      exit 2
    end;
    let bindir = Filename.temp_dir "march_hermetic_bin_" "" in
    (* Absolute from here on: some cases build wrappers from inside a project. *)
    Unix.putenv "MARCH_TEST_BIN" abs;
    let link = Filename.concat bindir "march" in
    (try Unix.symlink abs link
     with Unix.Unix_error _ ->
       (* Symlinks unavailable — fall back to a copy. *)
       ignore (Sys.command (Printf.sprintf "cp %s %s && chmod +x %s"
                              (Filename.quote abs) (Filename.quote link)
                              (Filename.quote link))));
    let old_path = match Sys.getenv_opt "PATH" with Some p -> p | None -> "" in
    Unix.putenv "PATH" (bindir ^ ":" ^ old_path);
    (* Empty MARCH_HOME → no global toolchain resolves → path_prefix stays empty
       → the bare `march` in the subprocess commands hits our PATH symlink. *)
    Unix.putenv "MARCH_HOME" (Filename.temp_dir "march_hermetic_home_" "");
    (* The staged stdlib, when the dune rule passes it: march invoked through
       the PATH symlink resolves its stdlib exe-relative from the LINK's
       directory on macOS, and finds none for the on-demand modules. *)
    (match Sys.getenv_opt "MARCH_TEST_STDLIB_DIR" with
     | Some d when d <> "" ->
       let d = if Filename.is_relative d then Filename.concat (Sys.getcwd ()) d else d in
       Unix.putenv "MARCH_STDLIB" d
     | _ -> ());
    (* The staged runtime, for the app cases that run a real native compile
       (same reason as the stdlib above). *)
    (match Sys.getenv_opt "MARCH_TEST_RUNTIME_DIR" with
     | Some d when d <> "" ->
       let d = if Filename.is_relative d then Filename.concat (Sys.getcwd ()) d else d in
       Unix.putenv "MARCH_RUNTIME_DIR" d
     | _ -> ())

let write_file path content =
  let oc = open_out path in
  output_string oc content;
  close_out oc

let contains s sub =
  let n = String.length s and k = String.length sub in
  let rec loop i =
    if i + k > n then false
    else if String.sub s i k = sub then true
    else loop (i + 1)
  in loop 0

(** Scaffold a fresh project, cd into it, run [f], then clean up.

    The prefix intentionally avoids the "test_" pattern so that
    [find_march_files] does not silently skip the scaffolded file — its
    name becomes the module name, which we need [march --check] to see. *)
let with_project ?(project_type=Project.Lib) f =
  let tmpdir = Filename.temp_dir "forge_buildcheck_" "" in
  let parent   = Filename.dirname tmpdir in
  let basename = Filename.basename tmpdir in
  Unix.rmdir tmpdir;
  let old_cwd = Sys.getcwd () in
  Unix.chdir parent;
  (match Scaffold.scaffold basename project_type with
   | Error msg ->
     Unix.chdir old_cwd;
     Alcotest.fail ("scaffold failed: " ^ msg)
   | Ok () -> ());
  let proj_root = Filename.concat parent basename in
  Unix.chdir proj_root;
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        let _ = Sys.command
            (Printf.sprintf "rm -rf %s" (Filename.quote proj_root))
        in ())
    (fun () -> f basename proj_root)

(** A minimal valid March module that will typecheck cleanly. *)
let good_module_source ~mod_name =
  Printf.sprintf
    "mod %s do\n\n  fn answer() : Int do\n    42\n  end\n\nend\n"
    mod_name

(** A module with a type error: concatenating an Int onto a String. *)
let broken_module_source ~mod_name =
  Printf.sprintf
    "mod %s do\n\n  fn broken() : String do\n    \"count=\" ++ 1\n  end\n\nend\n"
    mod_name

(** A module that typechecks cleanly but triggers an unused_binding warning
    on its second parameter. *)
let warning_module_source ~mod_name =
  Printf.sprintf
    "mod %s do\n\n  fn f(x : Int, unused_param : Int) : Int do\n    x\n  end\n\nend\n"
    mod_name

(* --------------------------------------------------- forge fix --contracts *)

let read_file_text path =
  let ic = open_in path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic; s

(* `bump` reuses its Box in place, so it is in the default generation scope;
   `add` is verified clean but has nothing to protect. *)
let contracts_module ~mod_name =
  Printf.sprintf
    "mod %s do\n\n\
    \  ptype Box = Box(Int, String)\n\n\
    \  fn bump(b : Box) : Box do\n\
    \    match b do\n\
    \      Box(x, y) -> Box(x + 1, y)\n\
    \    end\n\
    \  end\n\n\
    \  fn add(a : Int, b : Int) : Int do\n\
    \    a + b\n\
    \  end\n\n\
     end\n"
    mod_name

(* What `forge fix --contracts` shells out to, run directly and with BOTH
   streams captured.  Without this the suite can only say "nothing was
   inserted", which is true of a clean compile that found no candidate AND of
   a compile that died before printing anything — two very different bugs. *)
let report_contracts_output file =
  let tmp = Filename.temp_file "report_contracts" ".out" in
  let rc =
    (* The SAME command shape Cmd_fix issues -- and, since 2026-09-18, that
       shape carries NO --no-cap-strict, so this exercises the capability
       ceiling for real on a main-less module.  The fixture below declares
       `fn add`, a stdlib namesake: that is exactly what used to root
       `BigInt.add` & co. and charge `IO.Console` to the module
       (specs/progress/2026-09-18-cap-ceiling-rooted-stdlib-namesakes.md).
       Keep the `add`; it is what makes this test a regression guard. *)
    Sys.command
      (Printf.sprintf "march --compile --report-contracts %s > %s 2>&1"
         (Filename.quote file) (Filename.quote tmp)) in
  let ic = open_in tmp in
  let out = really_input_string ic (in_channel_length ic) in
  close_in ic;
  (try Sys.remove tmp with Sys_error _ -> ());
  (rc, out)

let test_fix_contracts_inserts_and_is_idempotent () =
  setup_hermetic_march ();
  with_project ~project_type:Project.Lib (fun name root ->
      ignore name;
      let f = Filename.concat (Filename.concat root "lib") "boxes.march" in
      write_file f (contracts_module ~mod_name:"Boxes");
      (* Non-vacuity: prove the compiler emits a candidate for `bump` before
         asserting that forge applied one.  A failure here names the actual
         compiler output instead of leaving an empty diff to guess at. *)
      let (rc, out) = report_contracts_output f in
      if rc <> 0 || not (contains out "`bump`") then
        Alcotest.failf
          "march --compile --report-contracts did not report `bump` (rc=%d):\n%s"
          rc out;
      (match Cmd_fix.run ~contracts:true () with
       | Ok _ -> ()
       | Error e -> Alcotest.failf "forge fix --contracts failed: %s" e);
      let after = read_file_text f in
      Alcotest.(check bool) "bump got the attribute" true
        (contains after "@[no_alloc]\n  fn bump");
      Alcotest.(check bool) "add did not (no reuse to protect)" false
        (contains after "@[no_alloc]\n  fn add");
      (* A second run must be a no-op: bump now carries the attribute, so it
         is out of scope. *)
      (match Cmd_fix.run ~contracts:true () with
       | Ok _ -> () | Error e -> Alcotest.failf "second run failed: %s" e);
      Alcotest.(check string) "file unchanged by the second run" after
        (read_file_text f))

(* Every place a function's leading prose can sit, one reuse-candidate
   function per shape.  `contracts_module` has none of them, which is how the
   doc-string parse error (specs/progress/2026-09-22-forge-fix-contracts-
   comment-block.md) survived: an attribute is legal ONLY directly before
   `fn` -- after the `doc` string and below any `--` comment -- and a fix
   that lands anywhere else either reads wrong or does not parse. *)
let contracts_documented_module ~mod_name =
  let fn_ name k =
    Printf.sprintf
      "fn %s(b : Box) : Box do\n\
      \    match b do\n\
      \      Box(x, y) -> Box(x + %d, y)\n\
      \    end\n\
      \  end\n\n" name k in
  Printf.sprintf
    "mod %s do\n\n\
    \  ptype Box = Box(Int, String)\n\n\
    \  -- A leading comment block,\n\
    \  -- two lines long.\n\
    \  %s\
    \  doc \"A documented function.\"\n\
    \  %s\
    \  -- A comment above a doc string.\n\
    \  doc \"Documented and commented.\"\n\
    \  %s\
    \  doc \"A doc string above a comment.\"\n\
    \  -- The comment between them.\n\
    \  %s\
    \  doc \"The doc on the fn's own line.\" %s\
    \  @[no_warn_recursion] %s\
     end\n"
    mod_name
    (fn_ "commented" 1) (fn_ "documented" 2) (fn_ "comment_then_doc" 3)
    (fn_ "doc_then_comment" 4) (fn_ "same_line_doc" 5) (fn_ "same_line_attr" 6)

let test_fix_contracts_documented_result_compiles () =
  setup_hermetic_march ();
  with_project ~project_type:Project.Lib (fun name root ->
      ignore name;
      let f = Filename.concat (Filename.concat root "lib") "docs.march" in
      write_file f (contracts_documented_module ~mod_name:"Docs");
      (* The fixture itself must compile, or a later parse failure proves
         nothing about the fix. *)
      let check_rc () =
        let tmp = Filename.temp_file "fix_contracts_check" ".out" in
        let rc = Sys.command
            (Printf.sprintf "march --check %s > %s 2>&1"
               (Filename.quote f) (Filename.quote tmp)) in
        let out = read_file_text tmp in
        (try Sys.remove tmp with Sys_error _ -> ());
        (rc, out) in
      (match check_rc () with
       | (0, _) -> ()
       | (rc, out) -> Alcotest.failf "fixture does not check (rc=%d):\n%s" rc out);
      let names = [ "commented"; "documented"; "comment_then_doc";
                    "doc_then_comment"; "same_line_doc"; "same_line_attr" ] in
      let (rc, out) = report_contracts_output f in
      List.iter (fun n ->
          if rc <> 0 || not (contains out ("`" ^ n ^ "`")) then
            Alcotest.failf "--report-contracts did not report `%s` (rc=%d):\n%s"
              n rc out) names;
      (match Cmd_fix.run ~contracts:true () with
       | Ok _ -> ()
       | Error e -> Alcotest.failf "forge fix --contracts failed: %s" e);
      let after = read_file_text f in
      (* The fixed file must still parse and typecheck. *)
      (match check_rc () with
       | (0, _) -> ()
       | (rc, out) ->
         Alcotest.failf "the fixed file does not check (rc=%d):\n%s\n--- file ---\n%s"
           rc out after);
      (* ...with the attribute on the right function, below the prose. *)
      List.iter (fun (what, frag) ->
          if not (contains after frag) then
            Alcotest.failf "%s: expected %S in\n%s" what frag after)
        [ "below the comment block",
          "  -- two lines long.\n  @[no_alloc]\n  fn commented(";
          "below the doc string",
          "  doc \"A documented function.\"\n  @[no_alloc]\n  fn documented(";
          "below comment and doc",
          "  doc \"Documented and commented.\"\n  @[no_alloc]\n  fn comment_then_doc(";
          "below doc and comment",
          "  -- The comment between them.\n  @[no_alloc]\n  fn doc_then_comment(";
          "inline after a same-line doc",
          "  doc \"The doc on the fn's own line.\" @[no_alloc] fn same_line_doc(";
          "inline after a same-line attribute",
          "  @[no_warn_recursion] @[no_alloc] fn same_line_attr(" ];
      (* Every function now carries the attribute, so nothing is left to
         report and a second run is a no-op. *)
      let (rc2, out2) = report_contracts_output f in
      if rc2 <> 0 || contains out2 "no_alloc_candidate" then
        Alcotest.failf "second --report-contracts still reports (rc=%d):\n%s" rc2 out2;
      (match Cmd_fix.run ~contracts:true () with
       | Ok _ -> () | Error e -> Alcotest.failf "second run failed: %s" e);
      Alcotest.(check string) "file unchanged by the second run" after
        (read_file_text f))

let test_fix_without_contracts_inserts_nothing () =
  setup_hermetic_march ();
  with_project ~project_type:Project.Lib (fun name root ->
      ignore name;
      let f = Filename.concat (Filename.concat root "lib") "boxes.march" in
      write_file f (contracts_module ~mod_name:"Boxes");
      (match Cmd_fix.run () with
       | Ok _ -> () | Error e -> Alcotest.failf "forge fix failed: %s" e);
      Alcotest.(check bool) "no contract inserted without --contracts" false
        (contains (read_file_text f) "@[no_alloc]"))

let test_fix_contracts_honors_forge_toml_globs () =
  setup_hermetic_march ();
  with_project ~project_type:Project.Lib (fun name root ->
      ignore name;
      let f = Filename.concat (Filename.concat root "lib") "boxes.march" in
      write_file f (contracts_module ~mod_name:"Boxes");
      let toml = Filename.concat root "forge.toml" in
      let cur = read_file_text toml in
      write_file toml (cur ^ "\n[contracts]\nno_alloc = [\"*add\"]\n");
      (match Cmd_fix.run ~contracts:true () with
       | Ok _ -> () | Error e -> Alcotest.failf "forge fix --contracts failed: %s" e);
      Alcotest.(check bool) "add is in scope via the glob" true
        (contains (read_file_text f) "@[no_alloc]\n  fn add"))

(* ------------------------------------------- forge fix PATH: cap results *)

(* ocap phase 1 (specs/plans/2026-11-10-ocap-p1-result-plan.md, Task 11):
   capability operations return [Result(T, CapError)], and `forge fix PATH`
   rewrites code that used the value, outside any project. *)

let cap_fix_before = {|mod Shapes do
  needs IO.Console
  needs IO.Clock

  fn greet(name : String) : () do
    println("hello, " ++ name)
  end

  fn show(o : Option(Int)) : () do
    match o do
    Some(v) -> println(v)
    None -> ()
    end
  end

  fn later() : Int do
    System.now_ms() + 1000
  end

  fn helper() do
    println("from helper")
  end

  fn twice() : () do
    helper()
  end

  fn main() needs IO.Console, IO.Clock do
    greet("world")
    show(Some(1))
    println(later() > 0)
    twice()
  end
end
|}

let cap_fix_after = {|mod Shapes do
  needs IO.Console
  needs IO.Clock

  fn greet(name : String) : () do
    println("hello, " ++ name)
    ()
  end

  fn show(o : Option(Int)) : () do
    match o do
    Some(v) -> Authority.ignore(println(v))
    None -> ()
    end
  end

  fn later() : Int do
    Authority.must(System.now_ms()) + 1000
  end

  fn helper() do
    println("from helper")
  end

  fn twice() : () do
    helper()
    ()
  end

  fn main() needs IO.Console, IO.Clock do
    greet("world")
    show(Some(1))
    println(later() > 0)
    twice()
  end
end
|}

let test_fix_paths_cap_results () =
  setup_hermetic_march ();
  let dir = Filename.temp_dir "forge_fix_paths_" "" in
  let f = Filename.concat dir "shapes.march" in
  write_file f cap_fix_before;
  (match Cmd_fix.run_paths [ dir ] with
   | Ok _ -> () | Error e -> Alcotest.failf "forge fix PATH failed: %s" e);
  Alcotest.(check string) "every shape rewritten" cap_fix_after (read_file_text f);
  (match Cmd_fix.run_paths [ dir ] with
   | Ok msg -> Alcotest.(check string) "a second run finds nothing"
                 "no auto-fixable diagnostics found" msg
   | Error e -> Alcotest.failf "second forge fix PATH failed: %s" e);
  let rc = Sys.command (Printf.sprintf "march --check %s > /dev/null 2>&1" (Filename.quote f)) in
  Alcotest.(check int) "the result typechecks" 0 rc

(* ocap phase 7b: `forge fix` migrates a program off the retired capability
   values: `main`'s removed `Cap` parameter becomes a `needs` clause, and a
   pass-through `Cap(IO.X)` parameter goes, with the argument at each call. *)
let retired_fix_before = {|mod Greeter do
  needs IO.Console

  fn greet(c : Cap(IO.Console), name : String) : () do
    println("hello, " ++ name)
    ()
  end

  fn main(c : Cap(IO.Console)) do
    greet(c, "world")
  end
end
|}

let retired_fix_after = {|mod Greeter do
  needs IO.Console

  fn greet(name : String) : () do
    println("hello, " ++ name)
    ()
  end

  fn main() needs IO.Console do
    greet("world")
  end
end
|}

let test_fix_paths_retired_caps () =
  setup_hermetic_march ();
  let dir = Filename.temp_dir "forge_fix_retired_" "" in
  let f = Filename.concat dir "greeter.march" in
  write_file f retired_fix_before;
  (match Cmd_fix.run_paths [ dir ] with
   | Ok _ -> () | Error e -> Alcotest.failf "forge fix PATH failed: %s" e);
  Alcotest.(check string) "main and the parameter rewritten" retired_fix_after (read_file_text f);
  (match Cmd_fix.run_paths [ dir ] with
   | Ok msg -> Alcotest.(check string) "a second run finds nothing"
                 "no auto-fixable diagnostics found" msg
   | Error e -> Alcotest.failf "second forge fix PATH failed: %s" e);
  let rc = Sys.command (Printf.sprintf "march --check %s > /dev/null 2>&1" (Filename.quote f)) in
  Alcotest.(check int) "the result typechecks" 0 rc

let test_fix_paths_only_filters_codes () =
  setup_hermetic_march ();
  let dir = Filename.temp_dir "forge_fix_only_" "" in
  let f = Filename.concat dir "only.march" in
  write_file f {|mod Only do
  needs IO.Console

  fn greet(name : String, unused : Int) : () do
    println("hello, " ++ name)
  end

  fn main() needs IO.Console do
    greet("world", 1)
  end
end
|};
  (match Cmd_fix.run_paths ~only:[ "cap_result_unhandled" ] [ dir ] with
   | Ok _ -> () | Error e -> Alcotest.failf "forge fix --only failed: %s" e);
  let after = read_file_text f in
  Alcotest.(check bool) "the capability result is fixed" true
    (contains after "println(\"hello, \" ++ name)\n    ()\n");
  Alcotest.(check bool) "the unused parameter is left alone" true
    (contains after "unused : Int")

let test_fix_paths_keeps_symlinks () =
  setup_hermetic_march ();
  let dir = Filename.temp_dir "forge_fix_link_" "" in
  let real = Filename.concat dir "real.march" in
  let link = Filename.concat dir "link.march" in
  write_file real cap_fix_before;
  Unix.symlink "real.march" link;
  (match Cmd_fix.run_paths ~only:[ "cap_result_unhandled" ] [ link ] with
   | Ok _ -> () | Error e -> Alcotest.failf "forge fix failed: %s" e);
  Alcotest.(check bool) "the link is still a link" true
    ((Unix.lstat link).Unix.st_kind = Unix.S_LNK);
  Alcotest.(check string) "the fix landed in the file it names" cap_fix_after (read_file_text real)

(* A directory holding a file and a symlink to it (test/two_node's
   node_b.march -> node_a.march): each fix lands once, not once per name. *)
let test_fix_paths_symlinked_twin_once () =
  setup_hermetic_march ();
  let dir = Filename.temp_dir "forge_fix_twin_" "" in
  let real = Filename.concat dir "a.march" in
  write_file real cap_fix_before;
  Unix.symlink "a.march" (Filename.concat dir "b.march");
  (match Cmd_fix.run_paths ~only:[ "cap_result_unhandled" ] [ dir ] with
   | Ok _ -> () | Error e -> Alcotest.failf "forge fix failed: %s" e);
  Alcotest.(check string) "each fix applied once" cap_fix_after (read_file_text real)

let test_fix_paths_no_files () =
  let dir = Filename.temp_dir "forge_fix_empty_" "" in
  match Cmd_fix.run_paths [ dir ] with
  | Error _ -> ()
  | Ok m -> Alcotest.failf "expected an error for a directory with no .march files, got %S" m

(* -------------------------------------------------------------- forge check *)

let test_check_clean_lib () =
  with_project ~project_type:Project.Lib (fun _name _root ->
      (* The scaffold emits a single valid lib file.  check should succeed. *)
      match Cmd_check.check () with
      | Ok _    -> ()
      | Error m -> Alcotest.fail ("expected Ok, got Error: " ^ m))

let test_check_catches_broken_orphan_in_lib () =
  with_project ~project_type:Project.Lib (fun _name root ->
      (* Add a broken sibling.  forge check must return Error. *)
      let orphan_path = Filename.concat root (Filename.concat "lib" "orphan.march") in
      write_file orphan_path (broken_module_source ~mod_name:"Orphan");
      match Cmd_check.check () with
      | Ok msg  -> Alcotest.fail ("expected Error, got Ok: " ^ msg)
      | Error _ -> ())

let test_check_passes_with_multiple_clean_files () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let extra = Filename.concat root (Filename.concat "lib" "helper.march") in
      write_file extra (good_module_source ~mod_name:"Helper");
      match Cmd_check.check () with
      | Ok _    -> ()
      | Error m -> Alcotest.fail ("expected Ok, got Error: " ^ m))

let test_check_empty_lib_fails () =
  with_project ~project_type:Project.Lib (fun name root ->
      (* Remove the scaffolded lib file — no .march files left. *)
      let scaffolded = Filename.concat root
          (Filename.concat "lib" (name ^ ".march")) in
      Sys.remove scaffolded;
      match Cmd_check.check () with
      | Ok msg  -> Alcotest.fail ("expected Error for empty lib, got Ok: " ^ msg)
      | Error _ -> ())

let test_check_reports_warnings_from_combined_module () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let extra = Filename.concat root (Filename.concat "lib" "warns.march") in
      write_file extra (warning_module_source ~mod_name:"Warns");
      (* A warning must not fail the build ... *)
      match Cmd_check.check () with
      | Error m -> Alcotest.fail ("expected Ok despite warning, got Error: " ^ m)
      | Ok _    -> ())

(** Regression test for a duplicate-declaration bug in [run_check_cmd]
    (bin/main.ml): each input file's auto-discovered/imported modules used
    to be nested inside that file's OWN wrapper DMod instead of emitted as
    flat top-level siblings, which (a) gave them the wrong qualified name
    and (b) hid cross-file duplicates from dedup — when N files were
    checked together, EACH file's independent [resolve_imports] call
    re-auto-discovers the whole search path, so any module visible to more
    than one input file got typechecked (and its diagnostics counted)
    once per file that saw it. Confirmed live against a real ~85-file
    project: checking 5 files together took 24x longer than checking 1,
    and a shared dependency's warning/error was counted once per file.
    Here: two clean files plus one file with a real warning must yield a
    total warning count of exactly 1, not once per other file in the
    batch (calls [Cmd_build.check_all] directly to inspect its returned
    warning count rather than relying on stderr text). *)
let test_check_does_not_duplicate_shared_module_diagnostics () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let extra1 = Filename.concat root (Filename.concat "lib" "helper1.march") in
      let extra2 = Filename.concat root (Filename.concat "lib" "helper2.march") in
      let warns  = Filename.concat root (Filename.concat "lib" "warns.march") in
      write_file extra1 (good_module_source ~mod_name:"Helper1");
      write_file extra2 (good_module_source ~mod_name:"Helper2");
      write_file warns (warning_module_source ~mod_name:"Warns");
      match Project.load () with
      | Error msg -> Alcotest.fail ("project load failed: " ^ msg)
      | Ok proj ->
        let lib_dir = Filename.concat proj.Project.root "lib" in
        let files = Cmd_build.find_march_files lib_dir in
        let lib_path_env = Cmd_build.lib_path_env proj in
        let cache_dir = Filename.concat proj.Project.root (Filename.concat ".forge" "check-cache") in
        let (failed, _errors, warnings) = Cmd_build.check_all ~lib_path_env ~cache_dir files in
        Alcotest.(check int) "check succeeds (warnings don't fail a build)" 0 failed;
        Alcotest.(check int)
          "Warns.march's single unused-param warning is counted exactly once, \
           not once per other file checked alongside it"
          1 warnings)

(** The clean-check marker is keyed on the compiler (ocap phase 3): a
    compiler that adds checks must not be answered by a marker the previous
    one wrote for the same sources. *)
let test_check_cache_key_includes_compiler () =
  let f = Filename.temp_file "check_key" ".march" in
  let oc = open_out f in
  output_string oc "mod K do\n  fn f() : Int do 1 end\nend\n";
  close_out oc;
  let key id = Cmd_build.check_all_cache_key ~lib_path_env:"" ~compiler_id:id [ f ] in
  Sys.remove f;
  Alcotest.(check bool) "same compiler, same key" true (key "a" = key "a");
  Alcotest.(check bool) "another compiler, another key" false (key "a" = key "b")

(** `--library` (a lib package's check) adds `capture_bare_callback`
    warnings, which the pass marker replays: a marker written without it
    must not answer a check with it. *)
let test_check_cache_key_includes_library () =
  let f = Filename.temp_file "check_key" ".march" in
  let oc = open_out f in
  output_string oc "mod K do\n  fn f() : Int do 1 end\nend\n";
  close_out oc;
  let key library = Cmd_build.check_all_cache_key ~library ~lib_path_env:"" ~compiler_id:"a" [ f ] in
  let lib, plain = key true, key false in
  Sys.remove f;
  Alcotest.(check bool) "library and plain checks have different keys" false (lib = plain)

(** Regression test for a stdlib-shadowing bug in [run_check_cmd]
    (bin/main.ml): the single-file `--check`/`--compile` path already strips
    a stdlib module from the combined declaration list when a project file
    shadows it by name (`extern_mod_names`, added specifically for a project
    `mod Crypto do` colliding with stdlib's own `Crypto`) — but the
    multi-file `check` subcommand never had the same guard, so both DMods
    named `Crypto` ended up in the combined module together. Confirmed live
    against two real ~85-file projects: an unrelated file shadowing stdlib
    `Crypto` corrupted typecheck state badly enough that a THIRD, completely
    unrelated file's own constructor became unresolvable, with no diagnostic
    pointing at the real cause. Minimizing the real repro down to three
    files was itself load-bearing: a bare two-constructor type used only
    through a same-file `Foo(n)` construction plus a same-file pattern match
    did NOT reproduce it — the corruption only showed up once (a) a
    SEPARATE file constructs the value via a qualified call (`Defs.make`)
    and (b) a THIRD file consumes it via a bare (unqualified) constructor
    pattern match, mirroring the real depot_url.march / depot_db_repo.march
    shape exactly. *)
let test_check_stdlib_shadow_does_not_corrupt_unrelated_module () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let shadow = Filename.concat root (Filename.concat "lib" "crypto_shadow.march") in
      let defs   = Filename.concat root (Filename.concat "lib" "defs.march") in
      let user   = Filename.concat root (Filename.concat "lib" "user_mod.march") in
      (* Shadows stdlib's own `Crypto` module by name. *)
      write_file shadow "mod Crypto do\n\n  fn dummy() : Int do\n    1\n  end\n\nend\n";
      (* Defines a two-constructor type and builds it via a qualified call
         site elsewhere, entirely unrelated to Crypto. *)
      write_file defs
        "mod Defs do\n\n  type Thing = Foo(Int) | Bar(String)\n\n  \
         fn make(n) do\n    Foo(n)\n  end\n\nend\n";
      (* Consumes Defs.make's result via a BARE (unqualified) constructor
         pattern match — the shape that broke in the real repro. *)
      write_file user
        "mod UserMod do\n\n  fn use_it(n) do\n    \
         match Defs.make(n) do\n    \
         Foo(x) -> x\n    \
         Bar(_) -> 0\n    end\n  end\n\nend\n";
      match Cmd_check.check () with
      | Error m -> Alcotest.fail ("expected Ok despite the stdlib-shadowing file, got Error: " ^ m)
      | Ok _    -> ())

(** Regression test for a module-ordering bug in [dependency_order_dmod_run]
    (lib/typecheck/typecheck.ml): sibling modules that mutually reference each
    other through QUALIFIED calls (a "soft" dependency — tolerated regardless
    of check order via pass-1 placeholders, see [prebind_mod_members]) can
    form a real cycle, e.g. a facade module delegating to an internal worker
    module which delegates back to the facade's own module.  One of those
    modules can ALSO bare-pattern-match a constructor owned by another sibling
    (a "hard" dependency — the defining module's DMod must actually be
    processed by [check_decl] first, since bare ctor names have no pass-1
    placeholder). The ordering DFS previously mixed both kinds of edges into
    one graph and picked whichever edge it reached an ancestor through first —
    so a soft-edge cycle could silently push the hard dependency's definer
    AFTER its bare-pattern-matching dependent, producing a spurious "I cannot
    find `Ctor`" error despite the constructor being correctly declared.
    Confirmed live against a real project (`conduit`): a base module
    delegating to `Conduit.API`, which calls into `Conduit.Worker`, which
    bare-matches a constructor (`WorkerError`) declared in the base module.
    Minimized here to the same three-module shape.

    The bug is order-sensitive: it only reproduces when the DMod carrying the
    hard dependency's DEFINITION is the first one the ordering DFS visits (it
    then sits "in progress" while recursing through the soft-edge cycle, so
    the hard dependent gets pushed to the output before it — see the fix's
    comment in [dependency_order_dmod_run] for the full mechanics).
    [Cmd_build.find_march_files] walks directory entries in ascending sorted
    order but PREPENDS each match, so the file list handed to `march check`
    ends up in *descending* alphabetical order — hence naming this file
    `zcore.march`: it sorts last ascending, so it is discovered FIRST. *)
let test_check_qualified_cycle_does_not_break_bare_ctor_ordering () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let core   = Filename.concat root (Filename.concat "lib" "zcore.march") in
      let facade = Filename.concat root (Filename.concat "lib" "facade.march") in
      let worker = Filename.concat root (Filename.concat "lib" "worker.march") in
      (* Core delegates to Facade via a QUALIFIED call (soft edge, tolerates
         any order) and declares a type whose constructor is only ever
         referenced BARE by a different sibling below (hard edge). *)
      write_file core
        "mod Core do\n\n  type CoreError = Bad(String)\n\n  \
         fn delegate(x) do\n    Facade.run(x)\n  end\n\nend\n";
      (* Facade delegates to Worker via a QUALIFIED call (soft edge). *)
      write_file facade
        "mod Facade do\n\n  fn run(x) do\n    Worker.process(x)\n  end\n\nend\n";
      (* Worker closes the qualified cycle back to Core, AND bare-matches
         Core's constructor — the hard edge that must win the ordering. *)
      write_file worker
        "mod Worker do\n\n  fn process(x) do\n    \
         match x do\n    \
         Bad(msg) -> msg\n    \
         _ -> \"\"\n    end\n  end\n\nend\n";
      match Cmd_check.check () with
      | Error m ->
        Alcotest.fail
          ("expected Ok despite the qualified-call cycle between Core/Facade/Worker, \
            got Error: " ^ m)
      | Ok _ -> ())

(** Rather than breaking PATH/MARCH_HOME to prove `march` isn't re-invoked
    (tried first — but that also perturbs `lib_path_env`, since
    `Toolchain.path_prefix ()` bakes the resolved toolchain's bin/ directly
    into the command string, so neutralizing toolchain resolution changes
    the cache key itself and defeats the cache on purpose), inspect the
    cache marker directly: exactly one marker after the first clean check,
    and its mtime unchanged after a second (should-be-cached) check — a
    real second invocation would rewrite it. *)
let test_check_cache_short_circuits_unchanged_rebuild () =
  with_project ~project_type:Project.Lib (fun _name root ->
      (match Cmd_check.check () with
       | Error m -> Alcotest.fail ("expected first check to pass: " ^ m)
       | Ok _    -> ());
      let cache_dir = Filename.concat root (Filename.concat ".forge" "check-cache") in
      if not (Sys.file_exists cache_dir) then
        Alcotest.fail "expected .forge/check-cache/ to exist after a clean check"
      else begin
        let markers = Sys.readdir cache_dir in
        (if Array.length markers <> 1 then
           Alcotest.fail (Printf.sprintf
             "expected exactly one cache marker after one clean check, got %d"
             (Array.length markers)));
        let marker_path = Filename.concat cache_dir markers.(0) in
        let mtime_before = (Unix.stat marker_path).Unix.st_mtime in
        (match Cmd_check.check () with
         | Error m -> Alcotest.fail ("expected second (cached) check to pass: " ^ m)
         | Ok _    -> ());
        let mtime_after = (Unix.stat marker_path).Unix.st_mtime in
        Alcotest.(check bool)
          "cache marker untouched by a cached repeat check (no real march invocation)"
          true (mtime_before = mtime_after)
      end)

(** A standalone lib project with no deps, for the check-cache tests. *)
let make_path_dep_project_for_cache () =
  let root = Filename.temp_dir "forge_cachedep_" "" in
  Unix.mkdir (Filename.concat root "lib") 0o755;
  write_file (Filename.concat root "forge.toml")
    "[package]\nname = \"leafc\"\nversion = \"0.1.0\"\ntype = \"lib\"\n";
  root

(* ------------------------------------------- check cache: warnings, lib path *)

(** Run [f] with a logging `march` first on PATH: each invocation appends
    its arguments to a log, then execs the compiler under test.  [f] gets a
    function returning how many logged invocations were `march check`.
    This proves whether the check ran, rather than inferring it from a
    marker file.  [with_logging_march_log] also hands [f] the log ([~log]),
    one line per invocation. *)
let with_logging_march_log f =
  let real =
    match Sys.getenv_opt "MARCH_TEST_BIN" with
    | Some rel when Filename.is_relative rel -> Filename.concat (Sys.getcwd ()) rel
    | Some abs -> abs
    | None -> Alcotest.fail "MARCH_TEST_BIN unset" in
  let dir = Filename.temp_dir "march_logging_bin_" "" in
  let log = Filename.concat dir "invocations.log" in
  let wrapper = Filename.concat dir "march" in
  write_file wrapper
    (Printf.sprintf "#!/bin/sh\nprintf '%%s\\n' \"$*\" >> %s\nexec %s \"$@\"\n"
       (Filename.quote log) (Filename.quote real));
  Unix.chmod wrapper 0o755;
  let old_path = Option.value ~default:"" (Sys.getenv_opt "PATH") in
  Unix.putenv "PATH" (dir ^ ":" ^ old_path);
  let checks () =
    if not (Sys.file_exists log) then 0
    else
      List.length
        (List.filter (fun l -> String.starts_with ~prefix:"check " l)
           (String.split_on_char '\n' (read_file_text log))) in
  Fun.protect
    ~finally:(fun () ->
        Unix.putenv "PATH" old_path;
        ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir))))
    (fun () -> f ~log checks)

let with_logging_march f = with_logging_march_log (fun ~log:_ checks -> f checks)

(** [f ()]'s result and everything written to fd 2 meanwhile, forge's own
    stderr and its subprocesses' alike. *)
let capture_stderr f =
  let tmp = Filename.temp_file "forge_stderr" ".txt" in
  flush stderr;
  let saved = Unix.dup Unix.stderr in
  let fd = Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o644 in
  Unix.dup2 fd Unix.stderr;
  Unix.close fd;
  let restore () = flush stderr; Unix.dup2 saved Unix.stderr; Unix.close saved in
  let r = (try f () with e -> restore (); raise e) in
  restore ();
  let text = read_file_text tmp in
  Sys.remove tmp;
  (r, text)

(** A symbolic link back to a directory on the walk's path (two of them,
    `sub -> .` and `again -> .`) made forge's directory walks double at every
    level, so `forge build` / `forge test` never returned.  Each walk now stops
    at the cycle; the alarm turns a hang into a failure. *)
let test_walks_stop_at_symlink_cycles () =
  let dir = Filename.temp_file "forge_walk_cycle_" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let write p = let oc = open_out p in output_string oc "mod M do\nend\n"; close_out oc in
  write (Filename.concat dir "foo.march");
  write (Filename.concat dir "test_foo.march");
  Unix.mkdir (Filename.concat dir "sub_dir") 0o755;
  (* A dot directory is no part of the library path (`.march/`, a cache). *)
  Unix.mkdir (Filename.concat dir ".march") 0o755;
  Unix.mkdir (Filename.concat dir ".march/cas") 0o755;
  Unix.symlink "." (Filename.concat dir "sub");
  Unix.symlink "." (Filename.concat dir "again");
  Unix.symlink ".." (Filename.concat dir "sub_dir/up");
  let rel p = String.sub p (String.length dir) (String.length p - String.length dir) in
  let within f =
    let old = Sys.signal Sys.sigalrm (Sys.Signal_handle (fun _ -> failwith "walk did not return in 10s")) in
    ignore (Unix.alarm 10);
    Fun.protect ~finally:(fun () -> ignore (Unix.alarm 0); Sys.set_signal Sys.sigalrm old) f
  in
  let sorted f = List.sort compare (List.map rel (within f)) in
  Alcotest.(check (list string)) "find_march_files" [ "/foo.march" ]
    (sorted (fun () -> Cmd_build.find_march_files dir));
  Alcotest.(check (list string)) "collect_lib_dirs" [ ""; "/sub_dir" ]
    (sorted (fun () -> Cmd_build.collect_lib_dirs dir));
  Alcotest.(check (list string)) "find_test_files" [ "/test_foo.march" ]
    (sorted (fun () -> Cmd_test.find_test_files dir));
  Alcotest.(check (list string)) "find_helper_files" [ "/foo.march" ]
    (sorted (fun () -> Cmd_test.find_helper_files dir));
  (* The rest: each ends, finds the real files, and never goes through a
     cyclic link (no `sub/`, `again/` or `up/` component in a result). *)
  let acyclic what (paths : string list) expect =
    let bad p = List.exists (fun c -> List.mem c [ "sub"; "again"; "up" ])
        (String.split_on_char '/' p) in
    Alcotest.(check (list string)) (what ^ ": no cyclic path") []
      (List.filter bad (List.map rel paths));
    List.iter (fun e ->
        Alcotest.(check bool) (what ^ " finds " ^ e) true
          (List.exists (fun p -> Filename.basename p = e) paths)) expect
  in
  acyclic "Cmd_build.lib_dir_sources" (within (fun () -> Cmd_build.lib_dir_sources dir)) [ "foo.march" ];
  acyclic "Cmd_build.find_files_with_ext" (within (fun () -> Cmd_build.find_files_with_ext ".march" dir)) [ "foo.march" ];
  acyclic "Cmd_lint.collect_march_files" (within (fun () -> Cmd_lint.collect_march_files dir)) [ "foo.march" ];
  acyclic "Cmd_format.collect_march_files" (within (fun () -> Cmd_format.collect_march_files dir)) [ "foo.march" ];
  acyclic "Cmd_fix.march_files_under" (within (fun () -> Cmd_fix.march_files_under dir)) [ "foo.march" ];
  acyclic "Cmd_audit.march_files_under" (within (fun () -> Cmd_audit.march_files_under dir)) [ "foo.march" ];
  acyclic "Topology.find_march_files" (within (fun () -> Topology.find_march_files dir)) [ "foo.march" ];
  acyclic "Resolver_api_surface.march_files_under"
    (within (fun () -> Resolver_api_surface.march_files_under dir)) [ "foo.march" ];
  acyclic "Resolver_cas_package.collect_files"
    (List.map (fun r -> Filename.concat dir r) (within (fun () -> Resolver_cas_package.collect_files dir)))
    [ "foo.march" ];
  acyclic "Archive_store.walk_dirs" (within (fun () -> Archive_store.walk_dirs [] dir)) [ "sub_dir" ];
  acyclic "Cmd_search.dep_source_dirs"
    (within (fun () -> Cmd_search.dep_source_dirs ~root:dir [ ("d", Project.PathDep dir) ])) [ "sub_dir" ];
  Unix.mkdir (Filename.concat dir "src") 0o755;
  Unix.symlink ".." (Filename.concat dir "src/up");
  (* Walked from src/: `up` reaches the project root, which is not on that
     walk's path, so it is entered once; inside it `src`, `sub` and `again`
     lead back onto the path and are not. *)
  Alcotest.(check (list string)) "Cmd_test.project_sources"
    [ "/src/up/foo.march"; "/src/up/test_foo.march" ]
    (sorted (fun () -> Cmd_test.project_sources dir));
  (* A link that leads nowhere is no source file.  [Sys.is_directory] raises
     on it, which ended `forge test` and `forge lint` with an internal error. *)
  Unix.symlink "/nowhere-at-all" (Filename.concat dir "src/gone.march");
  Alcotest.(check (list string)) "Cmd_test.project_sources, a dangling link"
    [ "/src/up/foo.march"; "/src/up/test_foo.march" ]
    (sorted (fun () -> Cmd_test.project_sources dir));
  List.iter (fun (what, found) ->
      Alcotest.(check (list string)) (what ^ ", a dangling link") []
        (List.filter (fun p -> Filename.basename p = "gone.march") found))
    [ ("Cmd_lint.collect_march_files", Cmd_lint.collect_march_files dir);
      ("Cmd_build.find_files_with_ext", Cmd_build.find_files_with_ext ".march" dir) ];
  ignore (Sys.command ("rm -rf " ^ Filename.quote dir))

let check_lib proj =
  let lib_dir = Filename.concat proj.Project.root "lib" in
  let files = Cmd_build.find_march_files lib_dir in
  let lib_path_env = Cmd_build.lib_path_env proj in
  let cache_dir = Filename.concat proj.Project.root (Filename.concat ".forge" "check-cache") in
  (* As `forge build` does: a lib package is checked with `--library`. *)
  Cmd_build.check_all ~library:(proj.Project.project_type = Project.Lib) ~lib_path_env ~cache_dir files

let load_proj () =
  match Project.load () with
  | Ok p -> p
  | Error m -> Alcotest.fail ("project load failed: " ^ m)

let triple = Alcotest.(triple int int int)

(** A check that passes with a warning is cached: the second run does not
    start `march check`, replays the same diagnostics (plain: stderr is not a
    terminal here) and returns the same counts. *)
let test_check_cache_replays_warnings () =
  with_logging_march (fun checks ->
      with_project ~project_type:Project.Lib (fun _name root ->
          write_file (Filename.concat root (Filename.concat "lib" "warns.march"))
            (warning_module_source ~mod_name:"Warns");
          let proj = load_proj () in
          let (r1, err1) = capture_stderr (fun () -> check_lib proj) in
          Alcotest.(check int) "first run starts march check" 1 (checks ());
          Alcotest.check triple "first run: passes with one warning" (0, 0, 1) r1;
          Alcotest.(check bool) "first run prints the warning" true
            (contains err1 "unused_param");
          let (r2, err2) = capture_stderr (fun () -> check_lib proj) in
          Alcotest.(check int) "second run starts no march check" 1 (checks ());
          Alcotest.check triple "second run: same counts" r1 r2;
          Alcotest.(check string) "second run replays the same diagnostics" err1 err2;
          Alcotest.(check bool) "replay to a non-terminal has no ANSI escapes" false
            (String.contains err2 '\027');
          (* And through `forge build` itself. *)
          (match capture_stderr (fun () -> Cmd_build.build ~release:false ()) with
           | (Ok _, err3) ->
             Alcotest.(check bool) "forge build replays the warning" true
               (contains err3 "unused_param")
           | (Error m, _) -> Alcotest.fail ("forge build failed: " ^ m));
          Alcotest.(check int) "forge build starts no march check" 1 (checks ())))

(* -------------------------------------------- forge fix: one compiler run *)

(* `forge fix` in a project asks the compiler ONCE for every file's fixes
   (`march --check-json F1 F2 ...`), as `forge check` checks the project in
   one `march check`; it used to run `march --check-json FILE` per file, each
   typechecking the whole dependency graph again (10 minutes a pass on a
   76-file project).  Three lib files each need a fix; one run fixes all
   three, and the next run finds nothing.
   (specs/progress/2026-12-03-forge-fix-one-compiler-run.md) *)

let unit_result_module ~mod_name ~fn_name =
  Printf.sprintf
    "mod %s do\n  needs IO.Console\n\n  fn %s(name : String) : () do\n    println(\"hello, \" ++ name)\n  end\nend\n"
    mod_name fn_name

let unit_result_module_fixed ~mod_name ~fn_name =
  Printf.sprintf
    "mod %s do\n  needs IO.Console\n\n  fn %s(name : String) : () do\n    println(\"hello, \" ++ name)\n    ()\n  end\nend\n"
    mod_name fn_name

let test_fix_project_one_compiler_run () =
  setup_hermetic_march ();
  Unix.putenv "MARCH_BIN" "";
  with_logging_march_log (fun ~log _checks ->
      with_project ~project_type:Project.Lib (fun _name root ->
          let lib f = Filename.concat (Filename.concat root "lib") f in
          let mods = [ ("alpha.march", "Alpha", "greet");
                       ("beta.march", "Beta", "wave");
                       ("gamma.march", "Gamma", "nod") ] in
          List.iter (fun (f, m, fn) ->
              write_file (lib f) (unit_result_module ~mod_name:m ~fn_name:fn)) mods;
          let check_json_runs () =
            if not (Sys.file_exists log) then 0
            else
              List.length
                (List.filter (fun l -> contains l "--check-json")
                   (String.split_on_char '\n' (read_file_text log))) in
          (match Cmd_fix.run () with
           | Ok m ->
             Alcotest.(check bool) ("all three fixed: " ^ m) true
               (contains m "3 files changed, 3 fixes applied")
           | Error e -> Alcotest.failf "forge fix failed: %s" e);
          List.iter (fun (f, m, fn) ->
              Alcotest.(check string) (f ^ " fixed") (unit_result_module_fixed ~mod_name:m ~fn_name:fn)
                (read_file_text (lib f))) mods;
          Alcotest.(check int) "one compiler run for the whole project" 1 (check_json_runs ());
          (match Cmd_fix.run () with
           | Ok m -> Alcotest.(check string) "the next run finds nothing"
                       "no auto-fixable diagnostics found" m
           | Error e -> Alcotest.failf "second forge fix failed: %s" e);
          Alcotest.(check int) "one more run for the second pass" 2 (check_json_runs ())))

(* A capturing closure passed to a bare callback parameter of a function in
   ANOTHER project file (forgepm's `Repo.transaction(f : DbConn -> ...)`):
   the `capture_into_pure` fix edits the callee's header, so its edits name
   that file, and `forge fix` applies them there.  It used to offer no fix
   at all for a callee outside the diagnostic's file.
   (specs/progress/2026-12-04-capture-fix-cross-file-callee.md) *)
let test_fix_capture_into_pure_cross_file () =
  setup_hermetic_march ();
  Unix.putenv "MARCH_BIN" "";
  with_project ~project_type:Project.Lib (fun _name root ->
      let lib f = Filename.concat (Filename.concat root "lib") f in
      write_file (lib "caller.march")
        "mod Caller do\n  needs IO\n\n  fn go() : Result(Int, String) do\n    Repo.transaction(fn x ->\n      match Authority.must(File.read(\"c.txt\")) do\n        Ok(_) -> Ok(x)\n        Err(_) -> Err(\"no\")\n      end)\n  end\nend\n";
      write_file (lib "repo.march")
        "mod Repo do\n  fn transaction(f : Int -> Result(Int, String)) : Result(Int, String) do\n    f(1)\n  end\nend\n";
      (match Cmd_fix.run () with
       | Ok m ->
         Alcotest.(check bool) ("the callee is fixed, and the caller's wide `needs`: " ^ m) true
           (contains m "2 files changed, 3 fixes applied")
       | Error e -> Alcotest.failf "forge fix failed: %s" e);
      Alcotest.(check string) "the callee's parameter and result get `needs c`"
        "mod Repo do\n  fn transaction(f : Int -> Result(Int, String) needs c) : Result(Int, String) needs c do\n    f(1)\n  end\nend\n"
        (read_file_text (lib "repo.march"));
      let caller = read_file_text (lib "caller.march") in
      Alcotest.(check bool) ("the caller's `needs IO` is narrowed to what it reads:\n" ^ caller) true
        (contains caller "mod Caller do\n  needs IO.FileRead\n");
      (match Cmd_fix.run () with
       | Ok m -> Alcotest.(check string) "nothing left" "no auto-fixable diagnostics found" m
       | Error e -> Alcotest.failf "second forge fix failed: %s" e))

let test_check_cache_lib_edit_reruns () =
  with_logging_march (fun checks ->
      with_project ~project_type:Project.Lib (fun _name root ->
          let warns = Filename.concat root (Filename.concat "lib" "warns.march") in
          write_file warns (warning_module_source ~mod_name:"Warns");
          let proj = load_proj () in
          ignore (capture_stderr (fun () -> check_lib proj));
          write_file warns (good_module_source ~mod_name:"Warns");
          let (r, _) = capture_stderr (fun () -> check_lib proj) in
          Alcotest.(check int) "an edited lib/ file re-runs march check" 2 (checks ());
          Alcotest.check triple "the edit fixed the warning" (0, 0, 0) r))

(** Editing a file of a path dependency, with forge.toml and MARCH_LIB_PATH
    unchanged, re-runs the check: the key hashes the library path's sources,
    not just its spelling. *)
let test_check_cache_path_dep_edit_reruns () =
  let dep_root = make_path_dep_project_for_cache () in
  Fun.protect ~finally:(fun () ->
      ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dep_root))))
    (fun () ->
      let leaf = Filename.concat dep_root (Filename.concat "lib" "leaf.march") in
      write_file leaf "mod Leaf do\n\n  fn value() : Int do\n    99\n  end\n\nend\n";
      with_logging_march (fun checks ->
          with_project ~project_type:Project.Lib (fun _name root ->
              let oc = open_out_gen [ Open_append ] 0o644 (Filename.concat root "forge.toml") in
              Printf.fprintf oc "\n[deps.leafc]\npath = %S\n" dep_root;
              close_out oc;
              write_file (Filename.concat root (Filename.concat "lib" "user_mod.march"))
                "mod UserMod do\n\n  fn use_leaf() : Int do\n    Leaf.value()\n  end\n\nend\n";
              let proj = load_proj () in
              let (r1, _) = capture_stderr (fun () -> check_lib proj) in
              Alcotest.check triple "first check passes" (0, 0, 0) r1;
              ignore (capture_stderr (fun () -> check_lib proj));
              Alcotest.(check int) "unchanged: cached" 1 (checks ());
              (* Break the dependency: Leaf.value now returns a String. *)
              write_file leaf
                "mod Leaf do\n\n  fn value() : String do\n    \"x\"\n  end\n\nend\n";
              let (r2, _) = capture_stderr (fun () -> check_lib proj) in
              Alcotest.(check int) "a path dependency's edit re-runs march check" 2 (checks ());
              Alcotest.(check bool) "and the re-run sees the break" true
                (let (failed, e, _) = r2 in failed = 1 && e > 0))))

let test_check_cache_never_caches_errors () =
  with_logging_march (fun checks ->
      with_project ~project_type:Project.Lib (fun _name root ->
          write_file (Filename.concat root (Filename.concat "lib" "orphan.march"))
            (broken_module_source ~mod_name:"Orphan");
          let proj = load_proj () in
          let (r1, _) = capture_stderr (fun () -> check_lib proj) in
          let (r2, _) = capture_stderr (fun () -> check_lib proj) in
          Alcotest.(check int) "a failing check runs every time" 2 (checks ());
          Alcotest.check triple "same result both times" r1 r2;
          Alcotest.(check bool) "it failed" true (let (f, _, _) = r1 in f = 1)))

let test_lib_dirs_of_env () =
  let env =
    Printf.sprintf "PATH=/x:$PATH MARCH_DEP_GRANTS=%s MARCH_LIB_PATH=%s "
      (Filename.quote "/g/grants.toml")
      (String.concat ":" (List.map Filename.quote [ "/a/lib"; "/b c/it's"; "/d" ])) in
  Alcotest.(check (list string)) "round-trips the quoted list"
    [ "/a/lib"; "/b c/it's"; "/d" ] (Cmd_build.lib_dirs_of_env env);
  Alcotest.(check (list string)) "no MARCH_LIB_PATH" [] (Cmd_build.lib_dirs_of_env "PATH=/x ")

(* -------------------------------------------------------------- forge build *)

let test_build_lib_with_broken_orphan_fails () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let orphan_path = Filename.concat root (Filename.concat "lib" "orphan.march") in
      write_file orphan_path (broken_module_source ~mod_name:"Orphan");
      match Cmd_build.build ~release:false () with
      | Ok out  -> Alcotest.fail ("expected Error, got Ok: " ^ out)
      | Error _ -> ())

let test_build_lib_clean_succeeds () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let extra = Filename.concat root (Filename.concat "lib" "helper.march") in
      write_file extra (good_module_source ~mod_name:"Helper");
      match Cmd_build.build ~release:false () with
      | Ok _    -> ()
      | Error m -> Alcotest.fail ("expected Ok, got Error: " ^ m))

let test_build_app_with_broken_orphan_fails_before_compile () =
  (* An app project with a broken orphan should fail orphan-check
     before invoking the LLVM backend.  We can observe this purely
     from the Error result; whether the binary would have compiled
     is irrelevant. *)
  with_project ~project_type:Project.App (fun _name root ->
      let orphan_path = Filename.concat root (Filename.concat "lib" "orphan.march") in
      write_file orphan_path (broken_module_source ~mod_name:"Orphan");
      match Cmd_build.build ~release:false () with
      | Ok out  -> Alcotest.fail ("expected Error, got Ok: " ^ out)
      | Error m ->
        (* Verify the failure is from typecheck, not from a later stage. *)
        let contains_substring s sub =
          let n = String.length s and k = String.length sub in
          let rec loop i =
            if i + k > n then false
            else if String.sub s i k = sub then true
            else loop (i + 1)
          in loop 0
        in
        Alcotest.(check bool)
          "error mentions typecheck failure"
          true
          (contains_substring m "typecheck"))

(* ------------------------------------- forge build: check alongside compile *)

(** Run [f] with a timing `march` first on PATH: it appends
    `<start|end> <check|compile> <seconds>` lines to a log around each
    invocation, and holds `march check` for [check_delay] seconds first, so a
    test can see whether the compile ran while the check did. *)
let with_timing_march ~check_delay f =
  let real =
    match Sys.getenv_opt "MARCH_TEST_BIN" with
    | Some rel when Filename.is_relative rel -> Filename.concat (Sys.getcwd ()) rel
    | Some abs -> abs
    | None -> Alcotest.fail "MARCH_TEST_BIN unset" in
  let dir = Filename.temp_dir "march_timing_bin_" "" in
  let log = Filename.concat dir "events.log" in
  let wrapper = Filename.concat dir "march" in
  write_file wrapper
    (Printf.sprintf
       "#!/bin/sh\n\
        now() { perl -MTime::HiRes=time -e 'printf \"%%.3f\", time'; }\n\
        case \"$1\" in check) k=check ;; --compile) k=compile ;; *) k=other ;; esac\n\
        echo \"start $k $(now)\" >> %s\n\
        [ \"$k\" = check ] && sleep %d\n\
        %s \"$@\"; rc=$?\n\
        echo \"end $k $(now)\" >> %s\n\
        exit $rc\n"
       (Filename.quote log) check_delay (Filename.quote real) (Filename.quote log));
  Unix.chmod wrapper 0o755;
  let old_path = Option.value ~default:"" (Sys.getenv_opt "PATH") in
  Unix.putenv "PATH" (dir ^ ":" ^ old_path);
  let event ev kind =
    let lines =
      if Sys.file_exists log then String.split_on_char '\n' (read_file_text log) else [] in
    List.find_map (fun l ->
        match String.split_on_char ' ' l with
        | [ e; k; t ] when e = ev && k = kind -> float_of_string_opt t
        | _ -> None) lines in
  Fun.protect
    ~finally:(fun () ->
        Unix.putenv "PATH" old_path;
        ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir))))
    (fun () -> f event)

let capture_fd2 f =
  let tmp = Filename.temp_file "forge_stderr" ".txt" in
  flush stderr;
  let saved = Unix.dup Unix.stderr in
  let fd = Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o644 in
  Unix.dup2 fd Unix.stderr;
  Unix.close fd;
  let restore () = flush stderr; Unix.dup2 saved Unix.stderr; Unix.close saved in
  let r = (try f () with e -> restore (); raise e) in
  restore ();
  let text = read_file_text tmp in
  Sys.remove tmp;
  (r, text)

let staging_dirs output =
  let dir = Filename.dirname output in
  List.filter (fun n -> String.starts_with ~prefix:".forge-compile." n)
    (Array.to_list (try Sys.readdir dir with Sys_error _ -> [||]))

(** An app's orphan check and its compile run at the same time: the compile
    starts before the (held) check ends.  The build succeeds, the check's
    warning is printed, the binary is in place and no staging is left. *)
let test_build_app_check_runs_alongside_compile () =
  with_timing_march ~check_delay:3 (fun event ->
      with_project ~project_type:Project.App (fun _name root ->
          write_file (Filename.concat root (Filename.concat "lib" "warns.march"))
            (warning_module_source ~mod_name:"Warns");
          match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
          | (Error m, err) -> Alcotest.failf "expected the app to build: %s\n%s" m err
          | (Ok output, err) ->
            Alcotest.(check bool) "the binary is in place" true (Sys.file_exists output);
            Alcotest.(check (list string)) "no staging left" [] (staging_dirs output);
            Alcotest.(check bool) "the check's warning is printed" true
              (contains err "unused_param");
            Alcotest.(check bool) "the compile's output names the real path, not the staging" false
              (contains err ".forge-compile.");
            Alcotest.(check bool) "the compile reports the real output path" true
              (contains err output);
            (match event "start" "compile", event "end" "check" with
             | Some cs, Some ce ->
               Alcotest.(check bool)
                 (Printf.sprintf "the compile started (%.2f) before the check ended (%.2f)" cs ce)
                 true (cs < ce)
             | _ -> Alcotest.fail "both the check and the compile should have run")))

(** A broken orphan still fails the build with "typecheck failed", and the
    previous binary is left untouched even though the compile (which does
    not see the orphan) ran meanwhile and could have finished first. *)
let test_build_app_broken_orphan_keeps_previous_binary () =
  with_project ~project_type:Project.App (fun name root ->
      let output =
        match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
        | (Ok o, _) -> o
        | (Error m, err) -> Alcotest.failf "first build should pass: %s\n%s" m err in
      let before = Digest.to_hex (Digest.file output) in
      (* Change what the compile would produce, and break an orphan. *)
      let entry = Filename.concat root (Filename.concat "lib" (name ^ ".march")) in
      write_file entry (read_file_text entry ^ "\n-- a change the compile would pick up\n");
      write_file (Filename.concat root (Filename.concat "lib" "orphan.march"))
        (broken_module_source ~mod_name:"Orphan");
      with_timing_march ~check_delay:3 (fun _event ->
          match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
          | (Ok o, _) -> Alcotest.failf "expected the broken orphan to fail the build: %s" o
          | (Error m, err) ->
            Alcotest.(check string) "the failure is the check's" "typecheck failed" m;
            if not (contains err "orphan.march") then
              Alcotest.failf "the check's error should be printed; stderr was:\n%s" err;
            Alcotest.(check string) "the previous binary is untouched" before
              (Digest.to_hex (Digest.file output));
            Alcotest.(check (list string)) "no staging left" [] (staging_dirs output)))

(** Scaffold a minimal standalone lib project by hand (no [Scaffold], since
    we need full control over its [deps] section): [name]/forge.toml +
    [name]/lib/, with [deps] entries pointing at other path-dep roots. *)
let make_path_dep_project ~name ~deps =
  let root = Filename.temp_dir ("forge_transdep_" ^ name ^ "_") "" in
  Unix.mkdir (Filename.concat root "lib") 0o755;
  let deps_lines = String.concat "" (List.map (fun (dep_name, dep_root) ->
      Printf.sprintf "%s = { path = %S }\n" dep_name dep_root) deps) in
  write_file (Filename.concat root "forge.toml")
    (Printf.sprintf
       "[package]\nname = %S\nversion = \"0.1.0\"\ntype = \"lib\"\n\n[deps]\n%s"
       name deps_lines);
  root

(** Regression test for forge's dependency resolver not walking transitive
    deps: a project depending on B (path dep), where B itself depends on C
    (path dep), never got C on its own MARCH_LIB_PATH — so C's modules were
    unreachable to the depending project's own code even though B could see
    them directly. Confirmed live: `scroll` depends on `bastion` (path/git
    dep), `bastion` itself depends on `depot` (git dep); scroll's own
    `forge check` failed with "Unknown module Pool" (a depot module) until
    [Cmd_build.lib_path_env] and [Cmd_deps.run]'s install walk were both
    made to recurse into each dep's own forge.toml. Repro: A depends on B
    via path; B depends on C via path; A's own code calls C's module
    directly (never imports B at all) — this only typechecks if C's lib/
    made it onto A's MARCH_LIB_PATH transitively through B. *)
let test_lib_path_env_walks_transitive_path_deps () =
  let c_root = make_path_dep_project ~name:"leafc" ~deps:[] in
  Fun.protect ~finally:(fun () ->
      let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote c_root)) in ())
    (fun () ->
      write_file (Filename.concat c_root (Filename.concat "lib" "leaf.march"))
        "mod Leaf do\n\n  fn value() : Int do\n    99\n  end\n\nend\n";
      let b_root = make_path_dep_project ~name:"midb" ~deps:["leafc", c_root] in
      Fun.protect ~finally:(fun () ->
          let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote b_root)) in ())
        (fun () ->
          write_file (Filename.concat b_root (Filename.concat "lib" "mid.march"))
            "mod Mid do\n\n  fn value() : Int do\n    1\n  end\n\nend\n";
          with_project ~project_type:Project.Lib (fun _name root ->
              let toml_path = Filename.concat root "forge.toml" in
              let oc = open_out_gen [Open_append] 0o644 toml_path in
              Printf.fprintf oc "\n[deps.midb]\npath = %S\n" b_root;
              close_out oc;
              let user_mod = Filename.concat root (Filename.concat "lib" "user_mod.march") in
              write_file user_mod
                "mod UserMod do\n\n  fn use_leaf() : Int do\n    Leaf.value()\n  end\n\nend\n";
              match Cmd_check.check () with
              | Error m ->
                Alcotest.fail
                  ("expected transitive dep leafc's Leaf module to be reachable \
                    through midb, got Error: " ^ m)
              | Ok _ -> ())))

(** Regression for the direct-vs-transitive same-name dep precedence bug.

    A depends DIRECTLY (path) on both [midb] and [leafc]; [midb] itself
    depends on [leafc] via a GIT dep (which resolves to the empty CAS dir
    and contributes NO lib path).  [collect_transitive_deps] used to walk
    DEPTH-FIRST: for [deps = [midb; leafc]] it descended into midb's deps and
    claimed midb's git `leafc` FIRST, so A's own direct path `leafc` was
    dropped as already-visited — leaving leafc's lib entirely off
    MARCH_LIB_PATH.  A's own code calling [Leaf.value()] then failed with
    "Unknown module Leaf" even though A directly path-deps leafc.

    This is the minimal shape of the observed bastion+depot+march_doc failure:
    bastion git-deps depot, the consumer path-deps depot, and depot's modules
    (Depot/Connection/Db/Pool + their constructors) all went unresolvable.

    The fix walks BREADTH-FIRST by depth, so every DIRECT dep is claimed
    before any transitive dep — the direct path dep wins. *)
let test_direct_path_dep_beats_transitive_git_dep () =
  let c_root = make_path_dep_project ~name:"leafc" ~deps:[] in
  Fun.protect ~finally:(fun () ->
      let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote c_root)) in ())
    (fun () ->
      write_file (Filename.concat c_root (Filename.concat "lib" "leaf.march"))
        "mod Leaf do\n\n  fn value() : Int do\n    99\n  end\n\nend\n";
      (* midb: same-named [leafc] dep, but via GIT (unresolvable — empty CAS). *)
      let b_root = Filename.temp_dir "forge_transdep_midb_" "" in
      Unix.mkdir (Filename.concat b_root "lib") 0o755;
      write_file (Filename.concat b_root "forge.toml")
        "[package]\nname = \"midb\"\nversion = \"0.1.0\"\ntype = \"lib\"\n\n\
         [deps]\nleafc = { git = \"https://example.invalid/leafc.git\", branch = \"main\" }\n";
      write_file (Filename.concat b_root (Filename.concat "lib" "mid.march"))
        "mod Mid do\n\n  fn value() : Int do\n    1\n  end\n\nend\n";
      Fun.protect ~finally:(fun () ->
          let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote b_root)) in ())
        (fun () ->
          with_project ~project_type:Project.Lib (fun _name root ->
              let toml_path = Filename.concat root "forge.toml" in
              let oc = open_out_gen [Open_append] 0o644 toml_path in
              (* midb declared BEFORE leafc so a depth-first walk hits midb's
                 transitive git `leafc` before A's own direct path `leafc`. *)
              Printf.fprintf oc "\n[deps.midb]\npath = %S\n" b_root;
              Printf.fprintf oc "\n[deps.leafc]\npath = %S\n" c_root;
              close_out oc;
              let user_mod = Filename.concat root (Filename.concat "lib" "user_mod.march") in
              write_file user_mod
                "mod UserMod do\n\n  fn use_leaf() : Int do\n    Leaf.value()\n  end\n\nend\n";
              match Cmd_check.check () with
              | Error m ->
                Alcotest.fail
                  ("expected A's DIRECT path dep leafc to win over midb's \
                    transitive git leafc, got Error: " ^ m)
              | Ok _ -> ())))

(** Regression test: `forge test`'s [Cmd_test.project_env] must prepend the
    same toolchain PATH prefix as `forge build`'s [Cmd_build.lib_path_env],
    so the bare `march` invoked by `forge test` resolves to the project's
    pinned `.march-version` rather than whatever `march` happens to be on
    the ambient PATH. Confirmed live: a project pinned to a toolchain other
    than the one on PATH had `forge check` honor the pin but `forge test`
    silently compile with the ambient (wrong) compiler. *)
let test_project_env_honors_toolchain_pin () =
  let old_march_home = Sys.getenv_opt "MARCH_HOME" in
  Fun.protect ~finally:(fun () ->
      match old_march_home with
      | Some h -> Unix.putenv "MARCH_HOME" h
      | None -> Unix.putenv "MARCH_HOME" "")
    (fun () ->
      with_project ~project_type:Project.Lib (fun _name root ->
          let home = Filename.temp_dir "march_home_" "" in
          Unix.putenv "MARCH_HOME" home;
          let bin = Filename.concat (Filename.concat (Filename.concat home "versions") "0.6.0") "bin" in
          let _ = Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote bin)) in
          let march_stub = Filename.concat bin "march" in
          let oc = open_out march_stub in
          output_string oc "#!/bin/sh\n";
          close_out oc;
          let _ = Sys.command (Printf.sprintf "chmod +x %s" (Filename.quote march_stub)) in
          let oc = open_out (Filename.concat root ".march-version") in
          output_string oc "0.6.0\n";
          close_out oc;
          match Project.load () with
          | Error m -> Alcotest.fail ("expected project to load: " ^ m)
          | Ok proj ->
            let (lib_path_env, _output, _all_lib_paths, toolchain_pfx) =
              Cmd_test.project_env proj in
            Alcotest.(check bool) "toolchain_pfx points at the pinned version's bin"
              true (contains toolchain_pfx "versions/0.6.0/bin");
            Alcotest.(check bool) "lib_path_env is prefixed with the toolchain PATH override"
              true (contains lib_path_env "versions/0.6.0/bin")))

(** Regression test: `forge test`'s [Cmd_test.project_env] must walk the
    dependency graph TRANSITIVELY, exactly as [Cmd_build.lib_path_env] does.

    [project_env] used to map [dep_to_lib_paths] over the DIRECT test-scope
    deps only, so a project depending on B (which itself depends on C) got
    C's lib/ on MARCH_LIB_PATH under `forge build`/`forge check` but NOT
    under `forge test` — tests calling a transitive dep's module failed with
    "Unknown module ..." even though the same call typechecked in lib/. *)
let test_project_env_walks_transitive_path_deps () =
  let c_root = make_path_dep_project ~name:"leafc" ~deps:[] in
  Fun.protect ~finally:(fun () ->
      let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote c_root)) in ())
    (fun () ->
      write_file (Filename.concat c_root (Filename.concat "lib" "leaf.march"))
        "mod Leaf do\n\n  fn value() : Int do\n    99\n  end\n\nend\n";
      let b_root = make_path_dep_project ~name:"midb" ~deps:["leafc", c_root] in
      Fun.protect ~finally:(fun () ->
          let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote b_root)) in ())
        (fun () ->
          write_file (Filename.concat b_root (Filename.concat "lib" "mid.march"))
            "mod Mid do\n\n  fn value() : Int do\n    1\n  end\n\nend\n";
          with_project ~project_type:Project.Lib (fun _name root ->
              let toml_path = Filename.concat root "forge.toml" in
              let oc = open_out_gen [Open_append] 0o644 toml_path in
              Printf.fprintf oc "\n[deps.midb]\npath = %S\n" b_root;
              close_out oc;
              match Project.load () with
              | Error m -> Alcotest.fail ("expected project to load: " ^ m)
              | Ok proj ->
                let (_env, _output, all_lib_paths, _pfx) = Cmd_test.project_env proj in
                let c_lib = Filename.concat c_root "lib" in
                Alcotest.(check bool)
                  "transitive dep leafc's lib/ is on the test MARCH_LIB_PATH"
                  true (List.mem c_lib all_lib_paths))))

(** Regression test: a `forge test` suite whose sibling test file fails to
    PARSE must fail, not compile the remaining files and report fewer tests
    with 0 failures. The compiled path builds one entry and discovers the rest
    via MARCH_LIB_PATH; the resolver used to drop an unparsable discovered file
    with a stderr note. Under --test it is now a positioned error
    (specs/2026-09-11-ci-tooling-fixes-design.md §5). *)
let test_forge_test_fails_on_unparsable_sibling () =
  with_project ~project_type:Project.Lib (fun _name root ->
      let test_dir = Filename.concat root "test" in
      Project.mkdir_p test_dir;
      write_file (Filename.concat test_dir "test_a.march")
        "mod TestA do\n  test \"a\" do\n    assert 1 == 1\n  end\nend\n";
      write_file (Filename.concat test_dir "test_b.march")
        "mod TestB do\n  test \"b\" do\n    assert (1 == 1\n  end\nend\n";
      match Cmd_test.run () with
      | Ok () -> Alcotest.fail "forge test succeeded with an unparsable sibling test file"
      | Error msg ->
        Alcotest.(check bool) "failure is the test compilation, not a project error"
          true (contains msg "test compilation failed"))

(** `forge test --reflection-parity` (review round 1 of reflection phase
    1b): a file whose ordinary refinement check fails is reported as a CHECK
    failure, not as a parity mismatch; a real mismatch (the swap-arms
    perturbation) is still parity RED; a clean file passes. *)
let with_parity_dir f =
  if Sys.command "command -v z3 >/dev/null 2>&1" <> 0 then Alcotest.skip ()
  else begin
    let dir = Filename.temp_dir "forge_parity_" "" in
    Fun.protect
      ~finally:(fun () -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir))))
      (fun () -> f dir)
  end

let parity_absv = "mod Absv do\n  fn absv(n : Int) : Int do\n    if n < 0 do 0 - n else n end\n  end\nend\n"

let test_parity_clean_file_passes () =
  with_parity_dir (fun dir ->
      let f = Filename.concat dir "absv.march" in
      write_file f parity_absv;
      match Cmd_test.run_reflection_parity ~lib_path_env:"" [ f ] with
      | Ok () -> ()
      | Error e -> Alcotest.failf "a clean file must pass: %s" e)

let test_parity_check_failure_is_not_parity_red () =
  with_parity_dir (fun dir ->
      let f = Filename.concat dir "bad.march" in
      write_file f
        "mod Bad do\n  fn need(n : {v : Int | v > 1}) : Int do n end\n  fn go() : Int do need(0) end\nend\n";
      match Cmd_test.run_reflection_parity ~lib_path_env:"" [ f ] with
      | Ok () -> Alcotest.fail "a failing check must fail the run"
      | Error e ->
        if contains e "parity RED" then Alcotest.failf "a check failure is not a parity mismatch: %s" e;
        if not (contains e "check failed") then Alcotest.failf "the error names the check failure: %s" e)

let test_parity_nothing_compared_fails () =
  with_parity_dir (fun dir ->
      let f = Filename.concat dir "flt.march" in
      write_file f "mod Flt do\n  fn g(n : Int) : Int do\n    if 2.0 == 2.0 do n + 1 else n - 1 end\n  end\nend\n";
      match Cmd_test.run_reflection_parity ~lib_path_env:"" [ f ] with
      | Ok () -> Alcotest.fail "a run that compared nothing must not pass"
      | Error e ->
        if contains e "parity RED" then Alcotest.failf "nothing compared is not a mismatch: %s" e;
        if not (contains e "compared nothing") then Alcotest.failf "the error says nothing was compared: %s" e)

let test_parity_mismatch_is_red () =
  with_parity_dir (fun dir ->
      let f = Filename.concat dir "absv.march" in
      write_file f parity_absv;
      Unix.putenv "MARCH_REFLECT_PERTURB" "swap-arms";
      let r =
        Fun.protect ~finally:(fun () -> Unix.putenv "MARCH_REFLECT_PERTURB" "")
          (fun () -> Cmd_test.run_reflection_parity ~lib_path_env:"" [ f ])
      in
      match r with
      | Ok () -> Alcotest.fail "swap-arms must make the net RED"
      | Error e -> if not (contains e "parity RED") then Alcotest.failf "a mismatch is parity RED: %s" e)

(** Lemma tests in `forge test` (specs/todos/2026-11-02-lemma-uses-beyond-refinement.md
    ideas 1 and 2): an unproved, false lemma fails the run with a
    counterexample; an unproved, true one passes as "tested, not proved"; a
    file with no lemma is not checked at all. *)
let lemma_count =
  "  fn count(xs : List(a)) : Int do\n    match xs do\n      Nil -> 0\n      Cons(_, t) -> 1 + count(t)\n    end\n  end\n"

let test_lemma_counterexample_fails () =
  with_parity_dir (fun dir ->
      let f = Filename.concat dir "short.march" in
      write_file f
        ("mod Short do\n" ^ lemma_count
       ^ "  @[lemma]\n  fn short(xs : List(a)) : {Unit | count(xs) <= 2} do\n    ()\n  end\nend\n");
      match Cmd_test.run_lemma_tests ~lib_path_env:"" [ f ] with
      | Ok () -> Alcotest.fail "a counterexample must fail the run"
      | Error e -> if not (contains e "lemma tests RED") then Alcotest.failf "a counterexample is lemma RED: %s" e)

let test_lemma_true_unproved_passes () =
  with_parity_dir (fun dir ->
      let f = Filename.concat dir "short.march" in
      write_file f
        ("mod Short do\n" ^ lemma_count
       ^ "  @[lemma]\n  fn nonneg(xs : List(a)) : {Unit | count(xs) >= 0 || count(xs) == 0 - 1} do\n    ()\n  end\nend\n");
      match Cmd_test.run_lemma_tests ~lib_path_env:"" [ f ] with
      | Ok () -> ()
      | Error e -> Alcotest.failf "a true lemma passes: %s" e)

let test_lemma_no_lemma_skips () =
  with_parity_dir (fun dir ->
      (* A file that does not even check: with no `@[lemma]` line it is never run. *)
      let f = Filename.concat dir "bad.march" in
      write_file f "mod Bad do\n  -- mentions @[lemma] only in a comment\n  fn f() : Int do undefined_name end\nend\n";
      match Cmd_test.run_lemma_tests ~lib_path_env:"" [ f ] with
      | Ok () -> ()
      | Error e -> Alcotest.failf "a file with no lemma is skipped: %s" e)

(** [forge audit --laws] (specs/2026-11-04-law-coverage-design.md §4): law
    coverage per package file, laws pooled across the package's files. *)
let law_cat = "  fn cat(xs : List(a), ys : List(a)) : List(a) do\n    match xs do\n      Nil -> ys\n      Cons(h, t) -> Cons(h, cat(t, ys))\n    end\n  end\n  fn other(n : Int) : Int do n + 1 end\n"

let law_cat_nil =
  "  @[lemma]\n  fn cat_nil(xs : List(a)) : {Unit | A.cat(xs, Nil) == xs} do\n    match xs do\n      Nil -> ()\n      Cons(_, t) -> cat_nil(t)\n    end\n  end\n"

let test_audit_laws_pooled () =
  with_parity_dir (fun dir ->
      let a = Filename.concat dir "a.march" and b = Filename.concat dir "b.march" in
      write_file a ("mod A do\n" ^ law_cat ^ "end\n");
      write_file b ("mod B do\n" ^ law_cat_nil ^ "end\n");
      let lib_path_env = Printf.sprintf "MARCH_LIB_PATH=%s " (Filename.quote dir) in
      match Cmd_audit.law_report ~lib_path_env ~strength:false [ a; b ] with
      | Error e -> Alcotest.failf "the report runs: %s" e
      | Ok lines ->
        let text = String.concat "\n" lines in
        (* One block per module, each listing only its own functions. *)
        let block header =
          let rec skip = function
            | [] -> []
            | l :: rest when String.starts_with ~prefix:header l -> take rest
            | _ :: rest -> skip rest
          and take = function l :: rest when String.starts_with ~prefix:"  " l -> l :: take rest | _ -> [] in
          skip lines
        in
        let a_block = block "law coverage: A: " and b_block = block "law coverage: B: " in
        if not (List.exists (fun l -> String.starts_with ~prefix:"  covered  cat  " l && contains l "(cat_nil)") a_block)
        then Alcotest.failf "a law in b.march covers cat in A's own block:\n%s" text;
        if not (List.exists (String.starts_with ~prefix:"  uncovered (public)  other  ") a_block) then
          Alcotest.failf "other is uncovered:\n%s" text;
        if List.exists (fun l -> contains l "  cat  ") b_block then Alcotest.failf "B's block does not list cat:\n%s" text;
        if List.exists (fun l -> contains l "uncovered (public)  cat  ") lines then
          Alcotest.failf "cat is never reported uncovered:\n%s" text;
        if contains text "B.A" then Alcotest.failf "no module is named B.A:\n%s" text)

let test_audit_laws_check_failure () =
  with_parity_dir (fun dir ->
      let a = Filename.concat dir "a.march" in
      write_file a "mod A do\n  fn f() : Int do undefined_name end\nend\n";
      let lib_path_env = Printf.sprintf "MARCH_LIB_PATH=%s " (Filename.quote dir) in
      match Cmd_audit.law_report ~lib_path_env ~strength:false [ a ] with
      | Ok _ -> Alcotest.fail "a file that does not check fails the report"
      | Error e -> if not (contains e "the check failed in") then Alcotest.failf "names the failing file: %s" e)

let test_audit_strength_needs_laws () =
  match Cmd_audit.laws_flags ~laws:false ~strength:true with
  | Ok () -> Alcotest.fail "--strength alone is refused"
  | Error e -> if not (contains e "--strength only applies with --laws") then Alcotest.failf "message: %s" e

(* --------------------------------------------------------------- forge run *)

(** [forge run] (INTERPRETED) must pass forge.toml's [[ffi]] sources through to
    the compiler as --ffi-c, exactly as `forge build` and interpreted
    `forge test` already do.

    Without them the compiler's [setup_interpreter_ffi] sees an empty
    [ffi_c_files], builds no shim .so, and every extern call dies at RUNTIME
    with "symbol not found for interpreter FFI (build the runtime, or run with
    --compile)" — i.e. an app declaring [[ffi]] sources could not be run
    interpreted AT ALL, only via --compile.

    This asserts on the PROGRAM'S OUTPUT (42), not merely on an Ok result:
    the extern is only actually resolved and called if the shim was built and
    dlopened, so a constant/short-circuit cannot satisfy it.  A status-only
    assertion would also be satisfied by a run that never reached the extern. *)
let test_run_interpreted_passes_ffi_sources () =
  with_project ~project_type:Project.App (fun name root ->
      (* A C shim OUTSIDE the runtime: the symbol exists nowhere unless
         forge passes --ffi-c and the compiler builds the shim .so. *)
      let c_dir = Filename.concat root "c" in
      Unix.mkdir c_dir 0o755;
      write_file (Filename.concat c_dir "shim.c")
        "#include <stdint.h>\nint64_t forge_run_ffi_triple(int64_t x) { return x * 3; }\n";
      let toml_path = Filename.concat root "forge.toml" in
      let oc = open_out_gen [Open_append] 0o644 toml_path in
      Printf.fprintf oc "\n[ffi]\nsources = [\"c/shim.c\"]\n";
      close_out oc;
      (* Overwrite the scaffolded entry with one that calls the extern. *)
      let entry = Filename.concat root (Filename.concat "lib" (name ^ ".march")) in
      let mod_name =
        String.mapi (fun i c -> if i = 0 then Char.uppercase_ascii c else c) name in
      write_file entry (Printf.sprintf
        "mod %s do\n\
        \  needs IO.Console\n\
        \  needs Ffi\n\
        \  needs IO.Foreign\n\n\
        \  extern \"shim\" : Cap(Ffi) do\n\
        \    fn triple(x: Int): Int = \"forge_run_ffi_triple\"\n\
        \  end\n\n\
        \  fn main() : Unit needs IO.Console, IO.Foreign do\n\
        \    println(int_to_string(triple(14)))\n\
        \    ()\n\
        \  end\n\
         end\n" mod_name);
      (* Capture stdout: the assertion is on the VALUE the extern returned. *)
      let out_file = Filename.concat root "run.out" in
      let saved = Unix.dup Unix.stdout in
      let fd = Unix.openfile out_file [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
      Unix.dup2 fd Unix.stdout;
      Unix.close fd;
      let result =
        Fun.protect
          ~finally:(fun () ->
              flush stdout; Unix.dup2 saved Unix.stdout; Unix.close saved)
          (fun () -> let r = Cmd_run.run () in flush stdout; r)
      in
      let output =
        try
          let ic = open_in_bin out_file in
          let n = in_channel_length ic in
          let s = really_input_string ic n in
          close_in ic; s
        with _ -> "(no output captured)"
      in
      (match result with
       | Error m ->
         Alcotest.fail
           ("forge run (interpreted) with [ffi] sources failed: " ^ m
            ^ "\n--- program output ---\n" ^ output)
       | Ok () -> ());
      Alcotest.(check bool)
        ("the extern actually ran and returned 14*3=42 (got: "
         ^ String.trim output ^ ")")
        true (contains output "42"))

(* -------------------------------------------------------------------- suite *)

(* ------------------------------------- forge fix: typed Actor.call migration *)

(* A project written against the untyped Actor.call API (before the typed
   form, specs/2026-12-15-typed-actor-call-design.md): the actor in one file,
   its callers in the entry, and every shape the rename has to reach -- a
   sentinel call (Actor.call and the actor_call builtin), the actor's own
   constructor with a placeholder for the channel, a handler that replies on
   one branch only, and one that keeps the channel in a closure through
   actor_reply_retain.  One `forge fix` must migrate it with no hand edit:
   call_untyped / reply_untyped renames, a project that checks with no error,
   a program that prints what it printed before (the expected output is what
   the pre-typed compiler's build printed), and a second run that changes
   nothing.  @MOD@ stands for the scaffold's module name.

   The untyped form is deprecated now
   (specs/progress/2026-12-18-actor-call-untyped-deprecation.md), so the same
   run goes on towards the typed form where that keeps the project checking:
   `Get` is typed (an untyped call of a typed handler still works).  Nothing
   else moves: `Parity` answers on one branch only and `Later` keeps its
   channel, so neither can be typed by machine, and the entry's `show` takes
   their calls' results, which keep the String error, together with `Get`'s
   and `bump`'s.  Typing those two would hand `show` both error types.  The
   deprecation warnings stay to say what is left. *)
let untyped_counter_before = {|mod Counter do

  type Req = GetReq | BumpReq | ParityReq | LaterReq

  actor Tally do
    state { n : Int }
    init  { n: 1 }

    on Get(reply_to) do
      Actor.reply(reply_to, state.n)
      state
    end

    on Bump(reply_to) do
      let m = state.n + 5
      actor_reply(reply_to, m)
      { n: m }
    end

    on Parity(reply_to) do
      if state.n % 2 == 0 do
        Actor.reply(reply_to, 0)
      else
        ()
      end
      state
    end

    on Later(reply_to) do
      let r = actor_reply_retain(reply_to)
      let answer = fn v -> Actor.reply(r, v)
      answer(state.n * 10)
      state
    end
  end

  fn start() do
    spawn(Tally)
  end

  fn bump(pid) do
    actor_call(pid, Bump(0), 1000)
  end

end
|}

let untyped_counter_after = {|mod Counter do

  type Req = GetReq | BumpReq | ParityReq | LaterReq

  actor Tally do
    state { n : Int }
    init  { n: 1 }

    on Get(reply_to : Reply(Int)) do
      Actor.reply(reply_to, state.n)
      state
    end

    on Bump(reply_to) do
      let m = state.n + 5
      actor_reply_untyped(reply_to, m)
      { n: m }
    end

    on Parity(reply_to) do
      if state.n % 2 == 0 do
        Actor.reply_untyped(reply_to, 0)
      else
        ()
      end
      state
    end

    on Later(reply_to) do
      let r = actor_reply_retain(reply_to)
      let answer = fn v -> Actor.reply_untyped(r, v)
      answer(state.n * 10)
      state
    end
  end

  fn start() do
    spawn(Tally)
  end

  fn bump(pid) do
    actor_call_untyped(pid, Bump(0), 1000)
  end

end
|}

let untyped_entry_before = {|mod @MOD@ do

  needs IO.Console

  fn show(r) needs IO.Console do
    match r do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ e)
    end
  end

  fn main() needs IO.Console do
    let pid = Counter.start()
    show(Actor.call(pid, Counter.GetReq, 1000))
    show(Counter.bump(pid))
    show(actor_call(pid, Counter.ParityReq, 1000))
    show(Actor.call(pid, Counter.LaterReq, 1000))
  end

end
|}

let untyped_entry_after = {|mod @MOD@ do

  needs IO.Console

  fn show(r) needs IO.Console do
    match r do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ e)
    end
  end

  fn main() needs IO.Console do
    let pid = Counter.start()
    show(Actor.call_untyped(pid, Counter.GetReq, 1000))
    show(Counter.bump(pid))
    show(actor_call_untyped(pid, Counter.ParityReq, 1000))
    show(Actor.call_untyped(pid, Counter.LaterReq, 1000))
  end

end
|}

let with_mod_name m src =
  match String.split_on_char '@' src with
  | before :: "MOD" :: after -> before ^ m ^ String.concat "@" after
  | _ -> src

let run_to_string cmd =
  let tmp = Filename.temp_file "fix_actor" ".out" in
  let rc = Sys.command (Printf.sprintf "%s > %s 2>&1" cmd (Filename.quote tmp)) in
  let out = read_file_text tmp in
  (try Sys.remove tmp with Sys_error _ -> ());
  (rc, out)

(* The codes `march --check` printed: each diagnostic's headline ends in
   `[code]`. *)
let diagnostic_codes out =
  List.filter_map (fun l ->
      let l = String.trim l in
      match String.rindex_opt l '[' with
      | Some i when String.ends_with ~suffix:"]" l && i > 0 && l.[i - 1] = ' ' ->
        Some (String.sub l (i + 1) (String.length l - i - 2))
      | _ -> None) (String.split_on_char '\n' out)

let test_fix_migrates_untyped_actor_call () =
  setup_hermetic_march ();
  with_project ~project_type:Project.App (fun name root ->
      let lib = Filename.concat root "lib" in
      let entry = Filename.concat lib (name ^ ".march") in
      let counter = Filename.concat lib "counter.march" in
      (* The scaffold's entry names the module; keep its name. *)
      let mod_name =
        let first = List.hd (String.split_on_char '\n' (read_file_text entry)) in
        match String.split_on_char ' ' first with
        | "mod" :: m :: _ -> m
        | _ -> Alcotest.failf "unexpected scaffolded entry: %s" first in
      write_file counter untyped_counter_before;
      write_file entry (with_mod_name mod_name untyped_entry_before);
      (* Non-vacuity: the untyped project no longer compiles as written. *)
      (match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
       | (Ok o, _) -> Alcotest.failf "the untyped project built before the fix: %s" o
       | (Error _, _) -> ());
      (match capture_fd2 (fun () -> Cmd_fix.run ()) with
       | (Ok _, _) -> ()
       | (Error e, err) -> Alcotest.failf "forge fix failed: %s\n%s" e err);
      Alcotest.(check string) "the actor's file: reply renames, and Get typed"
        untyped_counter_after (read_file_text counter);
      Alcotest.(check string) "the callers' file: call renames only"
        (with_mod_name mod_name untyped_entry_after) (read_file_text entry);
      (* No error is left, nor the rename hint: only the warnings that say
         the untyped form is deprecated. *)
      let (rc, out) = run_to_string
          (Printf.sprintf "MARCH_LIB_PATH=%s march --check %s"
             (Filename.quote lib) (Filename.quote entry)) in
      let codes = diagnostic_codes out in
      if rc <> 0
      || List.exists (fun c -> c <> "deprecated" && c <> "reply_param_unannotated") codes
      || not (List.mem "deprecated" codes) then
        Alcotest.failf "march --check after the fix (rc=%d):\n%s" rc out;
      let bin =
        match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
        | (Ok o, _) -> o
        | (Error m, err) -> Alcotest.failf "build after the fix failed: %s\n%s" m err in
      let (rc, out) = run_to_string (Filename.quote bin) in
      Alcotest.(check int) "the program exits 0" 0 rc;
      Alcotest.(check string) "the output it had before the fix" "1\n6\n0\n60\n" out;
      (* A second run applies nothing. *)
      (match capture_fd2 (fun () -> Cmd_fix.run ()) with
       | (Ok _, _) -> ()
       | (Error e, _) -> Alcotest.failf "second forge fix failed: %s" e);
      Alcotest.(check string) "second run: the actor's file is unchanged"
        untyped_counter_after (read_file_text counter);
      Alcotest.(check string) "second run: the entry is unchanged"
        (with_mod_name mod_name untyped_entry_after) (read_file_text entry))


(* Actor.call's error became an Actor.CallFailure
   (specs/progress/2026-12-18-call-error-type.md): `forge fix` moves code that
   matched the old error strings or used the error as text, with no hand
   edits, and the program prints what it printed before. *)
let call_failure_workers = {|mod Workers do

  actor Desk do
    state { held : Option(Reply(Int)) }
    init  { held: None }

    on Ask(reply_to : Reply(Int)) do
      Actor.abandon(reply_to, "busy")
      state
    end

    on Hold(reply_to : Reply(Int)) do
      match state.held do
        Some(r) -> Actor.abandon(r, "replaced")
        None -> ()
      end
      { held: Some(reply_to) }
    end

    on Get(reply_to : Reply(Int)) do
      Actor.reply(reply_to, 7)
      state
    end
  end

  fn start() do
    spawn(Desk)
  end

end
|}

let call_failure_entry_before = {|mod @MOD@ do

  needs IO.Console

  fn main() needs IO.Console do
    let pid = Workers.start()
    match Actor.call(pid, Workers.Ask, 1000) do
      Ok(n) -> println(int_to_string(n))
      Err("abandoned: busy") -> println("busy")
      Err(e) -> println("error: " ++ e)
    end
    match Actor.call(pid, Workers.Hold, 50) do
      Ok(n) -> println(int_to_string(n))
      Err(e) when e == "no reply (timeout or unhandled Call)" -> println("timed out")
      Err(e) -> println("error: " ++ e)
    end
    match Actor.call(pid, Workers.Get, 1000) do
      Ok(n) -> println(int_to_string(n))
      Err(e) -> println("error: " ++ e)
    end
    match Actor.call(pid, Workers.Ask, 1000) do
      Ok(_) -> println("?")
      Err(e) -> println(if e == "actor died" do "died" else "other: " ++ e end)
    end
  end

end
|}

let call_failure_entry_after = {|mod @MOD@ do

  needs IO.Console

  fn main() needs IO.Console do
    let pid = Workers.start()
    match Actor.call(pid, Workers.Ask, 1000) do
      Ok(n) -> println(int_to_string(n))
      Err(Actor.Abandoned("busy")) -> println("busy")
      Err(e) -> println("error: " ++ Actor.CallFailure.to_string(e))
    end
    match Actor.call(pid, Workers.Hold, 50) do
      Ok(n) -> println(int_to_string(n))
      Err(Actor.CallTimeout) -> println("timed out")
      Err(e) -> println("error: " ++ Actor.CallFailure.to_string(e))
    end
    match Actor.call(pid, Workers.Get, 1000) do
      Ok(n) -> println(int_to_string(n))
      Err(e) -> println("error: " ++ Actor.CallFailure.to_string(e))
    end
    match Actor.call(pid, Workers.Ask, 1000) do
      Ok(_) -> println("?")
      Err(e) -> println(if e == Actor.ActorDied do "died" else "other: " ++ Actor.CallFailure.to_string(e) end)
    end
  end

end
|}

let test_fix_migrates_call_failure () =
  setup_hermetic_march ();
  with_project ~project_type:Project.App (fun name root ->
      let lib = Filename.concat root "lib" in
      let entry = Filename.concat lib (name ^ ".march") in
      let mod_name =
        let first = List.hd (String.split_on_char '\n' (read_file_text entry)) in
        match String.split_on_char ' ' first with
        | "mod" :: m :: _ -> m
        | _ -> Alcotest.failf "unexpected scaffolded entry: %s" first in
      write_file (Filename.concat lib "workers.march") call_failure_workers;
      write_file entry (with_mod_name mod_name call_failure_entry_before);
      (* Non-vacuity: the String-error code no longer compiles. *)
      (match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
       | (Ok o, _) -> Alcotest.failf "the String-error project built before the fix: %s" o
       | (Error _, _) -> ());
      (match capture_fd2 (fun () -> Cmd_fix.run ()) with
       | (Ok _, _) -> ()
       | (Error e, err) -> Alcotest.failf "forge fix failed: %s\n%s" e err);
      Alcotest.(check string) "the callers' file"
        (with_mod_name mod_name call_failure_entry_after) (read_file_text entry);
      let (rc, out) = run_to_string
          (Printf.sprintf "MARCH_LIB_PATH=%s march --check %s"
             (Filename.quote lib) (Filename.quote entry)) in
      if rc <> 0 || String.trim out <> "" then
        Alcotest.failf "march --check after the fix (rc=%d):\n%s" rc out;
      let bin =
        match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
        | (Ok o, _) -> o
        | (Error m, err) -> Alcotest.failf "build after the fix failed: %s\n%s" m err in
      let (rc, out) = run_to_string (Filename.quote bin) in
      Alcotest.(check int) "the program exits 0" 0 rc;
      Alcotest.(check string) "the output the String error gave"
        "busy\ntimed out\n7\nother: abandoned: busy\n" out;
      (match capture_fd2 (fun () -> Cmd_fix.run ()) with
       | (Ok _, _) -> ()
       | (Error e, _) -> Alcotest.failf "second forge fix failed: %s" e);
      Alcotest.(check string) "second run: the entry is unchanged"
        (with_mod_name mod_name call_failure_entry_after) (read_file_text entry))


(* The untyped call form is deprecated
   (specs/progress/2026-12-18-actor-call-untyped-deprecation.md): a project
   written against it (Actor.call_untyped / Actor.reply_untyped and their
   builtins, a sentinel type, the actor's own constructor as a sentinel) is
   moved to the typed form by one `forge fix`, with no hand edits: each
   handler's channel annotated with the type it answers, its replies and
   calls renamed, and the callers' use of the error as text moved to
   `Actor.CallFailure.to_string`.  `Peek` answers values of two types, so its
   `T` cannot be inferred: it stays untyped, with the warnings saying so.
   Each call's result is matched where it is made: a helper taking the
   results of several calls (`fn show(r)`) is the case the old test above
   keeps, and its error type is not one the call_failure_string fix
   rewrites. *)
let deprecated_counter_before = {|mod Counter do

  type Req = GetReq | BumpReq | NameReq | PeekReq

  actor Tally do
    state { n : Int }
    init  { n: 1 }

    on Get(reply_to) do
      Actor.reply_untyped(reply_to, state.n)
      state
    end

    on Bump(reply_to) do
      let m = state.n + 5
      actor_reply_untyped(reply_to, m)
      { n: m }
    end

    on Name(reply_to) do
      if state.n > 3 do
        Actor.reply_untyped(reply_to, "big")
      else
        Actor.reply_untyped(reply_to, "small")
      end
      state
    end

    on Peek(reply_to) do
      if state.n > 3 do
        Actor.reply_untyped(reply_to, state.n)
      else
        Actor.reply_untyped(reply_to, "none")
      end
      state
    end
  end

  fn start() do
    spawn(Tally)
  end

  fn bump(pid) do
    actor_call_untyped(pid, Bump(0), 1000)
  end

end
|}

let deprecated_counter_after = {|mod Counter do

  type Req = GetReq | BumpReq | NameReq | PeekReq

  actor Tally do
    state { n : Int }
    init  { n: 1 }

    on Get(reply_to : Reply(Int)) do
      Actor.reply(reply_to, state.n)
      state
    end

    on Bump(reply_to : Reply(Int)) do
      let m = state.n + 5
      actor_reply(reply_to, m)
      { n: m }
    end

    on Name(reply_to : Reply(String)) do
      if state.n > 3 do
        Actor.reply(reply_to, "big")
      else
        Actor.reply(reply_to, "small")
      end
      state
    end

    on Peek(reply_to) do
      if state.n > 3 do
        Actor.reply_untyped(reply_to, state.n)
      else
        Actor.reply_untyped(reply_to, "none")
      end
      state
    end
  end

  fn start() do
    spawn(Tally)
  end

  fn bump(pid) do
    actor_call(pid, Bump, 1000)
  end

end
|}

let deprecated_entry_before = {|mod @MOD@ do

  needs IO.Console

  fn main() needs IO.Console do
    let pid = Counter.start()
    match Actor.call_untyped(pid, Counter.GetReq, 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ e)
    end
    match Counter.bump(pid) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ e)
    end
    match Actor.call_untyped(pid, Counter.NameReq, 1000) do
      Ok(s)  -> println(s)
      Err(e) -> println("error: " ++ e)
    end
    match Actor.call_untyped(pid, Counter.PeekReq, 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ e)
    end
  end

end
|}

let deprecated_entry_after = {|mod @MOD@ do

  needs IO.Console

  fn main() needs IO.Console do
    let pid = Counter.start()
    match Actor.call(pid, Counter.Get, 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ Actor.CallFailure.to_string(e))
    end
    match Counter.bump(pid) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ Actor.CallFailure.to_string(e))
    end
    match Actor.call(pid, Counter.Name, 1000) do
      Ok(s)  -> println(s)
      Err(e) -> println("error: " ++ Actor.CallFailure.to_string(e))
    end
    match Actor.call_untyped(pid, Counter.PeekReq, 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println("error: " ++ e)
    end
  end

end
|}

let test_fix_migrates_deprecated_call_form () =
  setup_hermetic_march ();
  with_project ~project_type:Project.App (fun name root ->
      let lib = Filename.concat root "lib" in
      let entry = Filename.concat lib (name ^ ".march") in
      let counter = Filename.concat lib "counter.march" in
      let mod_name =
        let first = List.hd (String.split_on_char '\n' (read_file_text entry)) in
        match String.split_on_char ' ' first with
        | "mod" :: m :: _ -> m
        | _ -> Alcotest.failf "unexpected scaffolded entry: %s" first in
      write_file counter deprecated_counter_before;
      write_file entry (with_mod_name mod_name deprecated_entry_before);
      (* What the untyped project printed: the baseline the typed one must
         match. *)
      let bin =
        match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
        | (Ok o, _) -> o
        | (Error m, err) -> Alcotest.failf "the untyped project did not build: %s\n%s" m err in
      let (rc, before_out) = run_to_string (Filename.quote bin) in
      Alcotest.(check int) "the untyped program exits 0" 0 rc;
      Alcotest.(check string) "the untyped program's output" "1\n6\nbig\n6\n" before_out;
      (match capture_fd2 (fun () -> Cmd_fix.run ()) with
       | (Ok _, _) -> ()
       | (Error e, err) -> Alcotest.failf "forge fix failed: %s\n%s" e err);
      Alcotest.(check string) "the actor's file" deprecated_counter_after (read_file_text counter);
      Alcotest.(check string) "the callers' file"
        (with_mod_name mod_name deprecated_entry_after) (read_file_text entry);
      (* What is left is Peek's: the warning that its channel needs a type
         by hand, and the deprecation of its replies and its call. *)
      let (rc, out) = run_to_string
          (Printf.sprintf "MARCH_LIB_PATH=%s march --check %s"
             (Filename.quote lib) (Filename.quote entry)) in
      Alcotest.(check int) "march --check after the fix exits 0" 0 rc;
      Alcotest.(check (list string)) "the warnings left: Peek's"
        [ "deprecated"; "deprecated"; "deprecated"; "reply_param_unannotated" ]
        (List.sort compare (diagnostic_codes out));
      if not (contains out "`Peek`" && contains out "different types") then
        Alcotest.failf "the remaining warning does not name Peek's two types:\n%s" out;
      let bin =
        match capture_fd2 (fun () -> Cmd_build.build ~release:false ()) with
        | (Ok o, _) -> o
        | (Error m, err) -> Alcotest.failf "build after the fix failed: %s\n%s" m err in
      let (rc, out) = run_to_string (Filename.quote bin) in
      Alcotest.(check int) "the program exits 0" 0 rc;
      Alcotest.(check string) "the output it had before the fix" before_out out;
      (match capture_fd2 (fun () -> Cmd_fix.run ()) with
       | (Ok _, _) -> ()
       | (Error e, _) -> Alcotest.failf "second forge fix failed: %s" e);
      Alcotest.(check string) "second run: the actor's file is unchanged"
        deprecated_counter_after (read_file_text counter);
      Alcotest.(check string) "second run: the entry is unchanged"
        (with_mod_name mod_name deprecated_entry_after) (read_file_text entry))


let () =
  setup_hermetic_march ();
  (* CI's macOS job keeps the native builds and runs and the symlink cases; the
     rest drives `march --check` and runs on Linux only. *)
  Alcotest.run "build_check"
  @@ Test_helpers.keep_os_sensitive ~groups:[ "forge build"; "forge run" ]
       ~cases:
         [ ("forge check", [ "directory walks stop at symlink cycles" ]);
           ("forge fix PATH",
            [ "a symlink stays a symlink"; "a file and a symlink to it are fixed once" ]) ]
  [
    "forge check", [
      Alcotest.test_case "clean lib project passes"          `Quick test_check_clean_lib;
      Alcotest.test_case "directory walks stop at symlink cycles" `Quick test_walks_stop_at_symlink_cycles;
      Alcotest.test_case "broken orphan in lib fails check"  `Quick test_check_catches_broken_orphan_in_lib;
      Alcotest.test_case "multiple clean files pass"         `Quick test_check_passes_with_multiple_clean_files;
      Alcotest.test_case "empty lib/ errors"                 `Quick test_check_empty_lib_fails;
      Alcotest.test_case "check reports warnings from combined module" `Quick
        test_check_reports_warnings_from_combined_module;
      Alcotest.test_case "check cache short-circuits unchanged rebuild" `Quick
        test_check_cache_short_circuits_unchanged_rebuild;
      Alcotest.test_case "check cache key includes the compiler" `Quick
        test_check_cache_key_includes_compiler;
      Alcotest.test_case "check cache key includes --library" `Quick
        test_check_cache_key_includes_library;
      Alcotest.test_case "check does not duplicate shared-module diagnostics" `Quick
        test_check_does_not_duplicate_shared_module_diagnostics;
      Alcotest.test_case "check: stdlib shadow does not corrupt an unrelated module" `Quick
        test_check_stdlib_shadow_does_not_corrupt_unrelated_module;
      Alcotest.test_case "check: qualified-call cycle does not break bare ctor ordering" `Quick
        test_check_qualified_cycle_does_not_break_bare_ctor_ordering;
      Alcotest.test_case "check cache replays warnings without re-running" `Quick
        test_check_cache_replays_warnings;
      Alcotest.test_case "check cache: a lib/ edit re-runs" `Quick
        test_check_cache_lib_edit_reruns;
      Alcotest.test_case "check cache: a path dependency edit re-runs" `Quick
        test_check_cache_path_dep_edit_reruns;
      Alcotest.test_case "check cache: errors are never cached" `Quick
        test_check_cache_never_caches_errors;
      Alcotest.test_case "lib_dirs_of_env parses the quoted path" `Quick
        test_lib_dirs_of_env;
      Alcotest.test_case "lib_path_env walks transitive path deps" `Quick
        test_lib_path_env_walks_transitive_path_deps;
      Alcotest.test_case "direct path dep beats transitive git dep of same name" `Quick
        test_direct_path_dep_beats_transitive_git_dep;
    ];
    "forge build", [
      Alcotest.test_case "lib with broken orphan fails build"     `Quick test_build_lib_with_broken_orphan_fails;
      Alcotest.test_case "clean lib builds (no binary emitted)"   `Quick test_build_lib_clean_succeeds;
      Alcotest.test_case "app with broken orphan fails in check"  `Quick test_build_app_with_broken_orphan_fails_before_compile;
      Alcotest.test_case "app: the check runs alongside the compile" `Quick
        test_build_app_check_runs_alongside_compile;
      Alcotest.test_case "app: a broken orphan keeps the previous binary" `Quick
        test_build_app_broken_orphan_keeps_previous_binary;
    ];
    "forge test", [
      Alcotest.test_case "project_env honors .march-version toolchain pin" `Quick
        test_project_env_honors_toolchain_pin;
      Alcotest.test_case "project_env walks transitive path deps" `Quick
        test_project_env_walks_transitive_path_deps;
      Alcotest.test_case "fails on an unparsable sibling test file" `Quick
        test_forge_test_fails_on_unparsable_sibling;
      Alcotest.test_case "--reflection-parity: a clean file passes" `Quick test_parity_clean_file_passes;
      Alcotest.test_case "--reflection-parity: a check failure is not parity RED" `Quick
        test_parity_check_failure_is_not_parity_red;
      Alcotest.test_case "--reflection-parity: a mismatch is parity RED" `Quick test_parity_mismatch_is_red;
      Alcotest.test_case "--reflection-parity: comparing nothing fails" `Quick test_parity_nothing_compared_fails;
      Alcotest.test_case "lemma tests: a counterexample fails the run" `Quick test_lemma_counterexample_fails;
      Alcotest.test_case "lemma tests: a true unproved lemma passes" `Quick test_lemma_true_unproved_passes;
      Alcotest.test_case "lemma tests: a file with no lemma is skipped" `Quick test_lemma_no_lemma_skips;
      Alcotest.test_case "audit --laws: laws pool across the package's files" `Quick test_audit_laws_pooled;
      Alcotest.test_case "audit --laws: a file that does not check fails it" `Quick test_audit_laws_check_failure;
      Alcotest.test_case "audit --laws: --strength needs --laws" `Quick test_audit_strength_needs_laws;
    ];
    "forge run", [
      Alcotest.test_case "interpreted run passes [ffi] sources to the compiler" `Quick
        test_run_interpreted_passes_ffi_sources;
    ];
    "forge fix", [
      Alcotest.test_case "one compiler run fixes every file of a project" `Quick
        test_fix_project_one_compiler_run;
      Alcotest.test_case "capture_into_pure fixes a callee in another file" `Quick
        test_fix_capture_into_pure_cross_file;
    ];
    "forge fix PATH", [
      Alcotest.test_case "rewrites capability results and is idempotent" `Quick
        test_fix_paths_cap_results;
      Alcotest.test_case "migrates retired capability values (ocap phase 7b)" `Quick
        test_fix_paths_retired_caps;
      Alcotest.test_case "a path with no .march files is an error" `Quick
        test_fix_paths_no_files;
      Alcotest.test_case "--only applies only the named codes" `Quick
        test_fix_paths_only_filters_codes;
      Alcotest.test_case "a symlink stays a symlink" `Quick
        test_fix_paths_keeps_symlinks;
      Alcotest.test_case "a file and a symlink to it are fixed once" `Quick
        test_fix_paths_symlinked_twin_once;
    ];
    "forge fix: typed Actor.call", [
      Alcotest.test_case "migrates an untyped project in one run" `Quick
        test_fix_migrates_untyped_actor_call;
      Alcotest.test_case "migrates Actor.call's String error to CallFailure" `Quick
        test_fix_migrates_call_failure;
      Alcotest.test_case "migrates the deprecated untyped call form to the typed one" `Quick
        test_fix_migrates_deprecated_call_form;
    ];
    "forge fix --contracts", [
      Alcotest.test_case "inserts @[no_alloc] and is idempotent" `Quick
        test_fix_contracts_inserts_and_is_idempotent;
      Alcotest.test_case "documented and commented fns: result compiles" `Quick
        test_fix_contracts_documented_result_compiles;
      Alcotest.test_case "plain forge fix inserts no contract" `Quick
        test_fix_without_contracts_inserts_nothing;
      Alcotest.test_case "forge.toml globs widen the scope" `Quick
        test_fix_contracts_honors_forge_toml_globs;
    ];
  ]
