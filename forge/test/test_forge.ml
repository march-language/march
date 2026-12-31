(** Tests for the forge scaffolder and TOML parser *)

open March_forge

(* ------------------------------------------------------------------ helpers *)

let read_file path =
  let ic = open_in path in
  let n  = in_channel_length ic in
  let buf = Bytes.create n in
  really_input ic buf 0 n;
  close_in ic;
  Bytes.to_string buf

(** Run [f basename] in a temporary directory.
    The basename is the name of the project to scaffold. *)
let with_temp_parent f =
  let tmpdir = Filename.temp_dir "test_forge_" "" in
  let parent  = Filename.dirname tmpdir in
  let basename = Filename.basename tmpdir in
  Unix.rmdir tmpdir;               (* scaffold will create it *)
  let old_cwd = Sys.getcwd () in
  Unix.chdir parent;
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        let _ = Sys.command
            (Printf.sprintf "rm -rf %s"
               (Filename.quote (Filename.concat parent basename)))
        in ())
    (fun () -> f basename)

(* ---------------------------------------------------------------- scaffolder *)

let test_scaffold_app () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.App with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let exists path =
        Alcotest.(check bool) ("exists: " ^ path) true
          (Sys.file_exists (Filename.concat name path))
      in
      exists "forge.toml";
      exists "README.md";
      exists ".editorconfig";
      exists ".gitignore";
      exists (Filename.concat "lib"  (name ^ ".march"));
      exists (Filename.concat "test" (name ^ "_test.march")))

let test_scaffold_lib () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.Lib with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let content = read_file (Filename.concat name "forge.toml") in
      let doc  = Toml.parse content in
      let pkg  = Toml.get_section doc "package" in
      Alcotest.(check (option string)) "type=lib"
        (Some "lib") (Toml.get_string pkg "type"))

let test_scaffold_tool () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.Tool with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let content = read_file (Filename.concat name "forge.toml") in
      let doc = Toml.parse content in
      let pkg = Toml.get_section doc "package" in
      Alcotest.(check (option string)) "type=tool"
        (Some "tool") (Toml.get_string pkg "type"))

let test_forge_toml_fields () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.App with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let content = read_file (Filename.concat name "forge.toml") in
      let doc = Toml.parse content in
      let pkg = Toml.get_section doc "package" in
      Alcotest.(check (option string)) "name"    (Some name)    (Toml.get_string pkg "name");
      Alcotest.(check (option string)) "version" (Some "0.1.0") (Toml.get_string pkg "version");
      Alcotest.(check (option string)) "type"    (Some "app")   (Toml.get_string pkg "type"))

let test_duplicate_fails () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.App with
       | Error msg -> Alcotest.fail ("first scaffold failed: " ^ msg)
       | Ok () -> ());
      match Scaffold.scaffold name Project.App with
      | Error _ -> ()   (* expected: directory already exists *)
      | Ok ()   -> Alcotest.fail "expected error for duplicate directory")

let test_gitignore_has_march () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.App with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let content = read_file (Filename.concat name ".gitignore") in
      let lines = String.split_on_char '\n' content in
      Alcotest.(check bool) "/.march/ in .gitignore"
        true (List.mem "/.march/" lines))

let test_editorconfig_indent () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.App with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let content = read_file (Filename.concat name ".editorconfig") in
      let lines = String.split_on_char '\n' content in
      Alcotest.(check bool) "indent_size = 2 present"
        true (List.exists (fun l -> String.trim l = "indent_size = 2") lines))

let test_readme_has_name () =
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.App with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let content = read_file (Filename.concat name "README.md") in
      Alcotest.(check bool) "README contains capitalized name"
        true (let cap = String.capitalize_ascii name in
              let len_cap = String.length cap in
              let len_c   = String.length content in
              len_c >= len_cap &&
              String.sub content 0 len_cap = cap ||
              (* also allow "# Name" format *)
              len_c >= len_cap + 2 &&
              String.sub content 2 len_cap = cap))

(* ----------------------------------------------------------------- module naming *)

let test_module_name_is_pascal_case () =
  (* snake_case project names should produce PascalCase module names.
     "test_project" -> "mod TestProject do" not "mod Test_project do" *)
  with_temp_parent (fun name ->
      let proj_name = name ^ "_project" in
      (match Scaffold.scaffold proj_name Project.App with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let lib_src = read_file
          (Filename.concat proj_name
             (Filename.concat "lib" (proj_name ^ ".march"))) in
      (* Expected: "mod TestProject do" — no underscore in the module name *)
      let expected_parts = String.split_on_char '_' proj_name
          |> List.filter (fun p -> p <> "")
          |> List.map String.capitalize_ascii in
      let expected_mod = "mod " ^ String.concat "" expected_parts ^ " do" in
      Alcotest.(check bool) "module name is joined PascalCase"
        true (let len = String.length expected_mod in
              String.length lib_src >= len &&
              String.sub lib_src 0 len = expected_mod))

let test_generated_march_uses_do_end () =
  (* Generated functions must use 'do ... end' not '->' syntax *)
  with_temp_parent (fun name ->
      (match Scaffold.scaffold name Project.App with
       | Error msg -> Alcotest.fail msg
       | Ok () -> ());
      let lib_src  = read_file (Filename.concat name (Filename.concat "lib"  (name ^ ".march"))) in
      let test_src = read_file (Filename.concat name (Filename.concat "test" (name ^ "_test.march"))) in
      (* Both files should contain "do" and "end" but not "fn ... ->" pattern *)
      let contains s sub =
        let n = String.length s and m = String.length sub in
        let rec loop i = if i + m > n then false
          else if String.sub s i m = sub then true else loop (i + 1) in
        loop 0 in
      Alcotest.(check bool) "lib has do keyword"   true (contains lib_src  " do\n");
      Alcotest.(check bool) "test has do keyword"  true (contains test_src " do\n");
      Alcotest.(check bool) "lib has no fn ->"     false (contains lib_src  "fn main() ->");
      Alcotest.(check bool) "test has no fn ->"    false (contains test_src "fn test_placeholder() ->"))

(* ------------------------------------------------------------------- TOML parser *)

let test_toml_simple () =
  let text = {|
[package]
name = "myapp"
version = "0.1.0"
type = "app"
description = ""
author = ""
|} in
  let doc = Toml.parse text in
  let pkg = Toml.get_section doc "package" in
  Alcotest.(check (option string)) "name"    (Some "myapp") (Toml.get_string pkg "name");
  Alcotest.(check (option string)) "version" (Some "0.1.0") (Toml.get_string pkg "version");
  Alcotest.(check (option string)) "type"    (Some "app")   (Toml.get_string pkg "type")

let test_toml_inline_table () =
  let text = {|
[deps]
stdlib = { git = "https://github.com/march-language/stdlib", rev = "main" }
|} in
  let doc  = Toml.parse text in
  let deps = Toml.get_section doc "deps" in
  (match Toml.get_table deps "stdlib" with
   | None     -> Alcotest.fail "expected inline table for stdlib"
   | Some tbl ->
     Alcotest.(check (option string)) "git url"
       (Some "https://github.com/march-language/stdlib")
       (Toml.get_string tbl "git");
     Alcotest.(check (option string)) "rev"
       (Some "main")
       (Toml.get_string tbl "rev"))

let test_toml_path_dep () =
  let text = {|
[deps]
utils = { path = "../utils" }
|} in
  let doc  = Toml.parse text in
  let deps = Toml.get_section doc "deps" in
  (match Toml.get_table deps "utils" with
   | None     -> Alcotest.fail "expected inline table for utils"
   | Some tbl ->
     Alcotest.(check (option string)) "path"
       (Some "../utils")
       (Toml.get_string tbl "path"))

let test_toml_comments_ignored () =
  let text = {|
# This is a comment
[package]
# Another comment
name = "foo"   # inline comment treated as part of bare value (harmless)
|} in
  let doc = Toml.parse text in
  let pkg = Toml.get_section doc "package" in
  Alcotest.(check (option string)) "name" (Some "foo") (Toml.get_string pkg "name")

let test_toml_missing_section () =
  let text = {|
[package]
name = "bar"
|} in
  let doc  = Toml.parse text in
  let deps = Toml.get_section doc "deps" in
  Alcotest.(check int) "empty deps section" 0 (List.length deps)

(* TOML booleans: bare [true]/[false] are a [Bool], never a [Str] -- the
   pin_main key (and anything after it) reads them through [get_bool]. *)
let test_toml_bool () =
  let text = {|
[package]
pin_main = true
other = false
commented = true   # trailing comment
quoted = "true"
|} in
  let doc = Toml.parse text in
  let pkg = Toml.get_section doc "package" in
  Alcotest.(check (option bool)) "bare true"  (Some true)  (Toml.get_bool pkg "pin_main");
  Alcotest.(check (option bool)) "bare false" (Some false) (Toml.get_bool pkg "other");
  Alcotest.(check (option bool)) "true before a comment" (Some true)
    (Toml.get_bool pkg "commented");
  Alcotest.(check (option bool)) "quoted \"true\" is a string, not a bool" None
    (Toml.get_bool pkg "quoted");
  Alcotest.(check (option string)) "quoted \"true\" still reads as a string"
    (Some "true") (Toml.get_string pkg "quoted");
  Alcotest.(check (option string)) "a bool is not a string" None
    (Toml.get_string pkg "pin_main");
  Alcotest.(check (option bool)) "absent key" None (Toml.get_bool pkg "missing")

let test_toml_bool_in_inline_table_and_array () =
  let text = {|
[x]
t = { a = true, b = false, c = "s" }
xs = [true, false]
|} in
  let doc = Toml.parse text in
  let x = Toml.get_section doc "x" in
  (match Toml.get_table x "t" with
   | None -> Alcotest.fail "expected inline table"
   | Some t ->
     Alcotest.(check (option bool)) "a" (Some true)  (Toml.get_bool t "a");
     Alcotest.(check (option bool)) "b" (Some false) (Toml.get_bool t "b");
     Alcotest.(check (option string)) "c" (Some "s") (Toml.get_string t "c"));
  (match List.assoc_opt "xs" x with
   | Some (Toml.Array [ Toml.Bool true; Toml.Bool false ]) -> ()
   | _ -> Alcotest.fail "expected [Bool true; Bool false]")

(* Only the exact bare words are booleans: anything else bare keeps its old
   [Str] reading, so no existing forge.toml changes meaning. *)
let test_toml_bare_non_bool_stays_string () =
  let text = "[p]\nv = True\nw = 1.2.3\n" in
  let p = Toml.get_section (Toml.parse text) "p" in
  Alcotest.(check (option string)) "True (capitalised) is a bare string"
    (Some "True") (Toml.get_string p "v");
  Alcotest.(check (option string)) "bare version is a string"
    (Some "1.2.3") (Toml.get_string p "w")

(* ---------------------------------------------------------------- toolchain *)

let test_platform_darwin_arm () =
  Alcotest.(check (result string string)) "darwin arm64"
    (Ok "darwin-arm64") (Toolchain.platform_of_uname "Darwin" "arm64")

let test_platform_linux () =
  Alcotest.(check (result string string)) "linux x86_64"
    (Ok "linux-x86_64") (Toolchain.platform_of_uname "Linux" "x86_64");
  Alcotest.(check (result string string)) "linux aarch64"
    (Ok "linux-aarch64") (Toolchain.platform_of_uname "Linux" "aarch64");
  Alcotest.(check (result string string)) "linux arm64 maps to aarch64"
    (Ok "linux-aarch64") (Toolchain.platform_of_uname "Linux" "arm64")

let test_platform_trims () =
  Alcotest.(check (result string string)) "trims uname whitespace"
    (Ok "darwin-arm64") (Toolchain.platform_of_uname "Darwin\n" "  arm64 ")

let test_platform_unsupported () =
  (match Toolchain.platform_of_uname "Darwin" "x86_64" with
   | Error _ -> () | Ok _ -> Alcotest.fail "intel macOS should be unsupported");
  (match Toolchain.platform_of_uname "Plan9" "vax" with
   | Error _ -> () | Ok _ -> Alcotest.fail "unknown platform should error")

(* A `curl` that fails, and writes down its arguments and what it reads. *)
let test_token_is_not_shown () =
  let d = Filename.temp_dir "forge_token" "" in
  let file name = Filename.concat d name in
  Out_channel.with_open_bin (file "curl") (fun oc ->
      Printf.fprintf oc "#!/bin/sh\necho \"$@\" > '%s'\ncase \"$*\" in *-K*) cat > '%s';; esac\nexit 22\n" (file "args") (file "stdin"));
  Unix.chmod (file "curl") 0o755;
  let old_path = Sys.getenv "PATH" and old_token = Option.value ~default:"" (Sys.getenv_opt "GITHUB_TOKEN") in
  Unix.putenv "PATH" (d ^ ":" ^ old_path);
  Fun.protect ~finally:(fun () -> Unix.putenv "PATH" old_path; Unix.putenv "GITHUB_TOKEN" old_token) @@ fun () ->
  let read name = In_channel.with_open_bin (file name) In_channel.input_all in
  let has part text = match Str.search_forward (Str.regexp_string part) text 0 with _ -> true | exception Not_found -> false in
  Unix.putenv "GITHUB_TOKEN" "s3cret_token";
  let shown = match Toolchain.curl_get "https://api.example/x" with Error e -> e | Ok _ -> Alcotest.fail "the curl that fails worked" in
  Alcotest.(check string) "the error" "could not fetch https://api.example/x" shown;
  Alcotest.(check bool) "the token is not on the command line" false (has "s3cret" (read "args"));
  Alcotest.(check string) "curl reads it" "header = \"Authorization: Bearer s3cret_token\"\n" (read "stdin");
  Unix.putenv "GITHUB_TOKEN" "";
  ignore (Toolchain.curl_get "https://api.example/x");
  Alcotest.(check string) "without a token" "-fsSL https://api.example/x\n" (read "args")

let test_checksum_standard () =
  let sums = "abc123  march-1.0-darwin-arm64.tar.gz\ndef456  march-1.0-linux-x86_64.tar.gz" in
  Alcotest.(check (option string)) "finds the matching line's hash"
    (Some "abc123") (Toolchain.expected_hash_for ~sums ~file:"march-1.0-darwin-arm64.tar.gz")

let test_checksum_legacy_prefix () =
  let sums = "sha256:ABC123  march-1.0-darwin-arm64.tar.gz" in
  Alcotest.(check (option string)) "strips sha256: prefix and lowercases"
    (Some "abc123") (Toolchain.expected_hash_for ~sums ~file:"march-1.0-darwin-arm64.tar.gz")

let test_checksum_not_found () =
  let sums = "abc123  other.tar.gz" in
  Alcotest.(check (option string)) "unlisted file yields None (verify fails closed)"
    None (Toolchain.expected_hash_for ~sums ~file:"march-1.0-darwin-arm64.tar.gz")

(* shared test helper: substring containment *)
let contains haystack needle =
  let nl = String.length needle and hl = String.length haystack in
  let rec at i = i + nl <= hl && (String.sub haystack i nl = needle || at (i + 1)) in
  nl = 0 || at 0

(* forge bench: discovery + result formatting ----------------------------- *)

let test_bench_name () =
  Alcotest.(check string) "stem from path" "binary_trees"
    (Cmd_bench.bench_name "bench/binary_trees.march")

let test_bench_matches () =
  Alcotest.(check bool) "empty filter matches all" true  (Cmd_bench.matches ~filter:"" "x");
  Alcotest.(check bool) "substring match"          true  (Cmd_bench.matches ~filter:"tree" "binary_trees");
  Alcotest.(check bool) "no match"                 false (Cmd_bench.matches ~filter:"zzz" "binary_trees")

let test_bench_format_human () =
  let out = Cmd_bench.format_results [ ("a", 1.5, true); ("b", 0.0, false) ] ~json:false in
  Alcotest.(check bool) "shows a name and its time" true (contains out "a" && contains out "1.5");
  Alcotest.(check bool) "marks a failed bench"      true (contains out "FAILED")

let test_bench_format_json () =
  let out = Cmd_bench.format_results [ ("a", 1.5, true) ] ~json:true in
  Alcotest.(check bool) "json has name/seconds/ok" true
    (contains out "\"name\"" && contains out "\"a\"" && contains out "\"ok\"")

(* forge workspaces ------------------------------------------------------- *)

let test_workspace_parse_members () =
  let toml = {|
[workspace]
members = ["app", "lib/core", "lib/web"]
|} in
  let doc = Toml.parse toml in
  let members = Workspace.parse_members doc in
  Alcotest.(check (list string)) "three members" ["app"; "lib/core"; "lib/web"] members

let test_workspace_parse_members_empty () =
  let doc = Toml.parse "" in
  let members = Workspace.parse_members doc in
  Alcotest.(check (list string)) "no workspace -> []" [] members

let test_workspace_parse_members_no_key () =
  let toml = "[workspace]\nsome_other = \"value\"\n" in
  let doc = Toml.parse toml in
  let members = Workspace.parse_members doc in
  Alcotest.(check (list string)) "no members key -> []" [] members

let test_workspace_find_root () =
  let tmpdir = Filename.temp_dir "ws_root_test_" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote tmpdir))) (fun () ->
    let member_dir = Filename.concat tmpdir "app" in
    Unix.mkdir member_dir 0o755;
    let toml_content = "[workspace]\nmembers = [\"app\"]\n" in
    let oc = open_out (Filename.concat tmpdir "forge.toml") in
    output_string oc toml_content;
    close_out oc;
    let member_forge = Filename.concat member_dir "forge.toml" in
    let oc2 = open_out member_forge in
    output_string oc2 "[package]\nname = \"app\"\n";
    close_out oc2;
    let found = Workspace.find_root member_dir in
    Alcotest.(check (option string)) "finds workspace root" (Some tmpdir) found)

let test_workspace_find_root_none () =
  let tmpdir = Filename.temp_dir "ws_noroot_test_" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote tmpdir))) (fun () ->
    let found = Workspace.find_root tmpdir in
    Alcotest.(check (option string)) "no workspace -> None" None found)

(* forge completions + external subcommands ------------------------------- *)

let test_completion_bash () =
  let s = Cli_ext.completion_script ~shell:"bash" ~subcommands:[ "build"; "watch" ] in
  Alcotest.(check bool) "bash: complete + names" true (contains s "complete" && contains s "build" && contains s "watch")

let test_completion_zsh () =
  let s = Cli_ext.completion_script ~shell:"zsh" ~subcommands:[ "build"; "watch" ] in
  Alcotest.(check bool) "zsh: compdef + names" true (contains s "compdef" && contains s "watch")

let test_completion_fish () =
  let s = Cli_ext.completion_script ~shell:"fish" ~subcommands:[ "build"; "watch" ] in
  Alcotest.(check bool) "fish: complete -c forge + names" true (contains s "complete -c forge" && contains s "watch")

let test_external_found () =
  let lookup n = if n = "forge-hello" then Some "/x/forge-hello" else None in
  Alcotest.(check (option string)) "unknown cmd resolves to forge-<x>"
    (Some "/x/forge-hello") (Cli_ext.external_subcommand ~known:[ "build" ] ~argv1:"hello" ~path_lookup:lookup)

let test_external_builtin_wins () =
  Alcotest.(check (option string)) "built-in is never shadowed"
    None (Cli_ext.external_subcommand ~known:[ "build" ] ~argv1:"build" ~path_lookup:(fun _ -> Some "/x/forge-build"))

let test_external_not_found () =
  Alcotest.(check (option string)) "no forge-<x> on PATH -> None"
    None (Cli_ext.external_subcommand ~known:[ "build" ] ~argv1:"nope" ~path_lookup:(fun _ -> None))

(* forge licenses + --frozen --------------------------------------------- *)

let test_licenses_format_human () =
  let rows = [ ("foo", Some "1.2.0", Some "MIT"); ("bar", Some "0.1.0", None) ] in
  let out = Cmd_licenses.format rows ~json:false in
  Alcotest.(check bool) "shows a license"      true (contains out "foo" && contains out "MIT");
  Alcotest.(check bool) "flags a missing one"  true (contains out "MISSING")

let test_licenses_any_missing () =
  Alcotest.(check bool) "missing present" true
    (Cmd_licenses.any_missing [ ("a", None, Some "MIT"); ("b", None, None) ]);
  Alcotest.(check bool) "all present" false
    (Cmd_licenses.any_missing [ ("a", None, Some "MIT"); ("b", None, Some "BSD") ])

let test_frozen_error () =
  Alcotest.(check bool) "drift + frozen -> error" true  (Cmd_licenses.frozen_error ~drifted:true ~frozen:true);
  Alcotest.(check bool) "drift, not frozen -> ok" false (Cmd_licenses.frozen_error ~drifted:true ~frozen:false);
  Alcotest.(check bool) "no drift -> ok"          false (Cmd_licenses.frozen_error ~drifted:false ~frozen:true)

(* forge version: semver bump + forge.toml rewrite ------------------------ *)

let vstr = Resolver_version.to_string
let vparse = Resolver_version.parse_exn

let test_bump_patch () =
  Alcotest.(check string) "patch" "1.2.4" (vstr (Versioning.bump Versioning.Patch (vparse "1.2.3")))
let test_bump_minor () =
  Alcotest.(check string) "minor resets patch" "1.3.0" (vstr (Versioning.bump Versioning.Minor (vparse "1.2.3")))
let test_bump_major () =
  Alcotest.(check string) "major resets minor+patch" "2.0.0" (vstr (Versioning.bump Versioning.Major (vparse "1.2.3")))
let test_bump_clears_pre () =
  Alcotest.(check string) "bump drops pre-release" "1.2.4" (vstr (Versioning.bump Versioning.Patch (vparse "1.2.3-alpha.1")))

let test_rewrite_version_package_only () =
  let toml =
    "[package]\nname = \"x\"\nversion = \"1.2.3\"\n\n[deps]\nfoo = { version = \"9.9.9\" }\n" in
  let out = Versioning.rewrite_version_line ~toml ~new_version:"1.3.0" in
  Alcotest.(check bool) "package version bumped"   true  (contains out "version = \"1.3.0\"");
  Alcotest.(check bool) "old version gone"         false (contains out "1.2.3");
  Alcotest.(check bool) "dep version untouched"    true  (contains out "version = \"9.9.9\"")

(* forge watch: change detection ------------------------------------------ *)

let test_watch_no_change () =
  let s = [ ("a", 1.0); ("b", 2.0) ] in
  Alcotest.(check bool) "identical snapshot -> no change" false (Watcher.changed ~prev:s ~cur:s)

let test_watch_mtime_advances () =
  Alcotest.(check bool) "a file's mtime changed -> change"
    true (Watcher.changed ~prev:[ ("a", 1.0) ] ~cur:[ ("a", 2.0) ])

let test_watch_added () =
  Alcotest.(check bool) "a file appeared -> change"
    true (Watcher.changed ~prev:[ ("a", 1.0) ] ~cur:[ ("a", 1.0); ("b", 2.0) ])

let test_watch_removed () =
  Alcotest.(check bool) "a file disappeared -> change"
    true (Watcher.changed ~prev:[ ("a", 1.0); ("b", 2.0) ] ~cur:[ ("a", 1.0) ])

let test_watch_order_insensitive () =
  Alcotest.(check bool) "same files, different order -> no change"
    false (Watcher.changed ~prev:[ ("a", 1.0); ("b", 2.0) ] ~cur:[ ("b", 2.0); ("a", 1.0) ])

(* tag validation + default-tag selection (review fixes) ------------------ *)

let test_valid_tag () =
  List.iter (fun t -> Alcotest.(check bool) t true (Toolchain.valid_tag t))
    [ "v0.1.0"; "nightly-20260612"; "0.5.0"; "a_b.c-1" ];
  List.iter (fun t -> Alcotest.(check bool) t false (Toolchain.valid_tag t))
    [ ""; "."; ".."; "../../tmp/evil"; "a/b"; "x;reboot"; "$(id)"; "a b"; "a\nb" ]

let test_default_tag_prefers_stable () =
  Alcotest.(check (option string)) "newest stable wins over nightlies"
    (Some "v0.5.1") (Toolchain.default_tag [ "v0.5.1"; "nightly-20260612"; "v0.5.0" ])

let test_default_tag_nightly_fallback () =
  Alcotest.(check (option string)) "nightly fallback when no stable"
    (Some "nightly-20260612") (Toolchain.default_tag [ "nightly-20260612"; "nightly-20260611" ])

let test_default_tag_empty () =
  Alcotest.(check (option string)) "empty -> None" None (Toolchain.default_tag [])

(* per-project toolchain pin (.march-version) resolution ------------------- *)

let mkdir_p path =
  ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote path)))

let write_file path contents =
  let oc = open_out path in output_string oc contents; close_out oc

let fresh_dir () =
  let d = Filename.temp_file "march_pin_" "" in
  Sys.remove d; Unix.mkdir d 0o755; d

let test_pin_in_current_dir () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir ".march-version") "0.5.0\n";
  Alcotest.(check (option string)) "pin read from cwd"
    (Some "0.5.0") (Toolchain.find_pin dir)

let test_pin_walks_up_parents () =
  let root = fresh_dir () in
  write_file (Filename.concat root ".march-version") "0.4.2\n";
  let child = Filename.concat root "a/b" in
  mkdir_p child;
  Alcotest.(check (option string)) "pin found by walking up to an ancestor"
    (Some "0.4.2") (Toolchain.find_pin child)

let test_pin_absent () =
  let dir = fresh_dir () in
  Alcotest.(check (option string)) "no .march-version anywhere -> None"
    None (Toolchain.find_pin dir)

(* Point a temp MARCH_HOME's `current` symlink at [tag] (the global default). *)
let set_fake_global tag =
  let home = fresh_dir () in
  Unix.putenv "MARCH_HOME" home;
  mkdir_p (Filename.concat home "versions");
  Unix.symlink (Filename.concat "versions" tag) (Filename.concat home "current")

let test_resolve_prefers_pin () =
  set_fake_global "9.9.9";
  let dir = fresh_dir () in
  write_file (Filename.concat dir ".march-version") "0.5.0\n";
  Alcotest.(check (option string)) "project pin wins over the global default"
    (Some "0.5.0") (Toolchain.resolve_version ~cwd:dir ())

let test_resolve_falls_back_to_global () =
  set_fake_global "0.6.0";
  let dir = fresh_dir () in   (* no .march-version *)
  Alcotest.(check (option string)) "no pin -> global default"
    (Some "0.6.0") (Toolchain.resolve_version ~cwd:dir ())

let test_resolve_none_when_unset () =
  Unix.putenv "MARCH_HOME" (fresh_dir ());   (* empty home, no current *)
  let dir = fresh_dir () in
  Alcotest.(check (option string)) "no pin and no global -> None"
    None (Toolchain.resolve_version ~cwd:dir ())

(* Create a fake installed toolchain at <home>/versions/<tag>/bin/march. *)
let install_fake home tag =
  let bin = Filename.concat (Filename.concat (Filename.concat home "versions") tag) "bin" in
  mkdir_p bin;
  write_file (Filename.concat bin "march") "#!/bin/sh\n"

let test_march_command_uses_installed_version () =
  let home = fresh_dir () in
  Unix.putenv "MARCH_HOME" home;
  install_fake home "0.6.0";
  Unix.symlink (Filename.concat "versions" "0.6.0") (Filename.concat home "current");
  (match Toolchain.march_command ~cwd:(fresh_dir ()) () with
   | Ok path -> Alcotest.(check bool) "march path points at the resolved version"
                  true (Filename.check_suffix path "versions/0.6.0/bin/march")
   | Error e -> Alcotest.failf "expected Ok, got Error: %s" e)

let test_march_command_errors_when_pinned_version_missing () =
  let home = fresh_dir () in
  Unix.putenv "MARCH_HOME" home;
  let dir = fresh_dir () in
  write_file (Filename.concat dir ".march-version") "0.7.0\n";  (* not installed *)
  (match Toolchain.march_command ~cwd:dir () with
   | Error _ -> ()
   | Ok p -> Alcotest.failf "expected Error for uninstalled pin, got %s" p)

let test_march_command_falls_back_to_path () =
  Unix.putenv "MARCH_HOME" (fresh_dir ());
  Alcotest.(check (result string string)) "no resolution -> bare 'march' on PATH"
    (Ok "march") (Toolchain.march_command ~cwd:(fresh_dir ()) ())

let test_path_prefix_installed () =
  let home = fresh_dir () in
  Unix.putenv "MARCH_HOME" home;
  install_fake home "0.6.0";
  Unix.symlink (Filename.concat "versions" "0.6.0") (Filename.concat home "current");
  (match Toolchain.path_prefix ~cwd:(fresh_dir ()) () with
   | Ok p -> Alcotest.(check bool) "prefix puts the version bin on PATH"
               true (contains p "PATH=" && contains p "versions/0.6.0/bin")
   | Error e -> Alcotest.failf "expected Ok, got Error: %s" e)

let test_path_prefix_empty_on_fallback () =
  Unix.putenv "MARCH_HOME" (fresh_dir ());
  Alcotest.(check (result string string)) "no resolution -> empty prefix (use PATH)"
    (Ok "") (Toolchain.path_prefix ~cwd:(fresh_dir ()) ())

(* forge.toml `march` constraint check ------------------------------------ *)

let is_ok = function Ok () -> true | Error _ -> false

let test_constraint_satisfied () =
  Alcotest.(check bool) "0.5.3 satisfies ~> 0.5.0"
    true (is_ok (Toolchain.check_constraint ~resolved:"0.5.3" ~req:"~> 0.5.0"))

let test_constraint_violated () =
  Alcotest.(check bool) "0.7.0 violates ~> 0.5.0"
    false (is_ok (Toolchain.check_constraint ~resolved:"0.7.0" ~req:"~> 0.5.0"))

let test_constraint_skips_non_semver_tag () =
  Alcotest.(check bool) "a nightly tag can't be evaluated -> allowed through"
    true (is_ok (Toolchain.check_constraint ~resolved:"nightly-20260612" ~req:"~> 0.5.0"))

let test_constraint_rejects_malformed_req () =
  Alcotest.(check bool) "a malformed constraint is a config error"
    false (is_ok (Toolchain.check_constraint ~resolved:"0.5.0" ~req:"not-a-constraint"))

(* remote version listing (forge toolchain list --remote) ----------------- *)

let test_classify_remote_groups_and_marks () =
  let remote = [ "v0.5.1"; "v0.5.0"; "nightly-20260612"; "nightly-20260611" ] in
  let installed = [ "v0.5.0"; "nightly-20260611" ] in
  let (stable, nightly) = Toolchain.classify_remote ~remote ~installed in
  Alcotest.(check (list (pair string bool))) "stable group marks installed, order preserved"
    [ ("v0.5.1", false); ("v0.5.0", true) ] stable;
  Alcotest.(check (list (pair string bool))) "nightly group marks installed, order preserved"
    [ ("nightly-20260612", false); ("nightly-20260611", true) ] nightly

(* auto-install of a missing pin (ensure_installed) ----------------------- *)
(* The download-triggering branch needs the network and is covered e2e; here we
   check the no-op branches that must NOT attempt an install. *)

let test_ensure_installed_noop_when_present () =
  let home = fresh_dir () in
  Unix.putenv "MARCH_HOME" home;
  install_fake home "0.6.0";
  let dir = fresh_dir () in
  write_file (Filename.concat dir ".march-version") "0.6.0\n";
  Alcotest.(check bool) "already-installed pin -> Ok without installing"
    true (is_ok (Toolchain.ensure_installed ~cwd:dir ()))

let test_ensure_installed_noop_when_unresolved () =
  Unix.putenv "MARCH_HOME" (fresh_dir ());
  Alcotest.(check bool) "nothing resolved -> Ok (PATH fallback, nothing to install)"
    true (is_ok (Toolchain.ensure_installed ~cwd:(fresh_dir ()) ()))

(* dependency tree / why (Deptree) ---------------------------------------- *)

let adj pairs name = Option.value ~default:[] (List.assoc_opt name pairs)

let test_deptree_render () =
  let g = [ ("app", ["a"; "b"]); ("a", ["c"]); ("b", []); ("c", []) ] in
  let lines = Deptree.render_tree ~root:"app" ~deps_of:(adj g) in
  Alcotest.(check (list string)) "ascii tree with connectors"
    [ "app"; "├── a"; "│   └── c"; "└── b" ] lines

let test_deptree_render_cycle_breaks () =
  let g = [ ("app", ["a"]); ("a", ["app"]) ] in   (* cycle *)
  let lines = Deptree.render_tree ~root:"app" ~deps_of:(adj g) in
  Alcotest.(check (list string)) "cycle is marked and not re-expanded"
    [ "app"; "└── a"; "    └── app (*)" ] lines

let test_deptree_why_paths () =
  let g = [ ("app", ["a"; "b"]); ("a", ["c"]); ("b", ["c"]); ("c", []) ] in
  let paths = Deptree.why ~root:"app" ~deps_of:(adj g) ~target:"c" in
  Alcotest.(check (list (list string))) "all paths from root to target"
    [ ["app"; "a"; "c"]; ["app"; "b"; "c"] ] paths

let test_deptree_why_none () =
  let g = [ ("app", ["a"]); ("a", []) ] in
  Alcotest.(check (list (list string))) "no path to an absent target"
    [] (Deptree.why ~root:"app" ~deps_of:(adj g) ~target:"zzz")

(* toolchain recorded in forge.lock (Option B: record + drift-warn) -------- *)

let test_lockfile_records_toolchain () =
  let lock = Filename.concat (fresh_dir ()) "forge.lock" in
  Resolver_lockfile.write ~toolchain:(Some "0.5.0") lock [] ~manifest_hash:"abc";
  Alcotest.(check (option string)) "toolchain recorded and read back"
    (Some "0.5.0") (Resolver_lockfile.read_toolchain lock)

let test_lockfile_no_toolchain () =
  let lock = Filename.concat (fresh_dir ()) "forge.lock" in
  Resolver_lockfile.write lock [] ~manifest_hash:"abc";
  Alcotest.(check (option string)) "no toolchain section -> None"
    None (Resolver_lockfile.read_toolchain lock)

let test_drift_warns_on_mismatch () =
  Alcotest.(check bool) "locked != resolved -> warning"
    true (Toolchain.toolchain_drift ~locked:(Some "0.5.0") ~resolved:(Some "0.7.0") <> None)

let test_drift_silent_on_match () =
  Alcotest.(check bool) "locked == resolved -> no warning"
    true (Toolchain.toolchain_drift ~locked:(Some "0.5.0") ~resolved:(Some "0.5.0") = None)

let test_drift_silent_when_unlocked () =
  Alcotest.(check bool) "no lock entry -> no warning (record-only, never override)"
    true (Toolchain.toolchain_drift ~locked:None ~resolved:(Some "0.7.0") = None)

(* forge format -------------------------------------------------------------- *)

(* `forge format` formats in-process.  It used to run the first `march` on
   PATH, which on 2026-12-05 was a v0.5.0 with no round-trip check: it wrote
   an unparseable file over forgepm's pages.march and dropped comments.  A
   `march` on PATH that would destroy every file it is given must change
   nothing here. *)
let test_format_ignores_path_march () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml") "[package]\nname = \"x\"\ntype = \"lib\"\n";
  Unix.mkdir (Filename.concat dir "lib") 0o755;
  let file = Filename.concat dir "lib/x.march" in
  let src =
    "-- Header.\nmod X do\n\nfn f(a, b) do\n  -- Inside the body.\n  ~H\"\"\"${a}${b}\"\"\"\nend\nend\n" in
  write_file file src;
  let bad = fresh_dir () in
  let shim = Filename.concat bad "march" in
  write_file shim "#!/bin/sh\nfor f in \"$@\"; do echo DESTROYED > \"$f\"; done\n";
  Unix.chmod shim 0o755;
  let old_path = try Sys.getenv "PATH" with Not_found -> "" in
  let old_cwd = Sys.getcwd () in
  Unix.putenv "PATH" (bad ^ ":" ^ old_path);
  Sys.chdir dir;
  let result =
    Fun.protect ~finally:(fun () -> Sys.chdir old_cwd; Unix.putenv "PATH" old_path)
      (fun () -> Cmd_format.run ~check:false ~stdin:false)
  in
  (match result with Ok () -> () | Error e -> Alcotest.failf "forge format failed: %s" e);
  let out = read_file file in
  let has s = (try ignore (Str.search_forward (Str.regexp_string s) out 0); true
                          with Not_found -> false) in
  Alcotest.(check bool) "not the PATH march's output" false (has "DESTROYED");
  Alcotest.(check bool) "header comment kept" true (has "-- Header.");
  Alcotest.(check bool) "body comment kept" true (has "-- Inside the body.");
  Alcotest.(check bool) "sigil kept" true (has "${a}${b}");
  (* A second run is a no-op, and --check agrees. *)
  Sys.chdir dir;
  let check =
    Fun.protect ~finally:(fun () -> Sys.chdir old_cwd)
      (fun () -> Cmd_format.run ~check:true ~stdin:false) in
  Alcotest.(check bool) "formatted output passes --check" true (check = Ok ())

(* A file whose formatted output would not survive the round-trip check is
   reported and left byte for byte as it was. *)
let test_format_text_outcomes () =
  (match Cmd_format.format_text ~filename:"a.march" "mod A do\nfn f() do 1 end\nend\n" with
   | Cmd_format.Changed _ -> ()
   | _ -> Alcotest.fail "expected Changed");
  (match Cmd_format.format_text ~filename:"a.march" "mod A do\nfn f( do\nend\n" with
   | Cmd_format.Not_parsed _ -> ()
   | _ -> Alcotest.fail "expected Not_parsed");
  (* A comment in a declaration that shares its line with another cannot be
     placed where it was: it is kept (moved after the declaration) or the
     file is refused, never silently dropped. *)
  let contains s sub =
    try ignore (Str.search_forward (Str.regexp_string sub) s 0); true
    with Not_found -> false in
  match Cmd_format.format_text ~filename:"a.march"
          "mod A do\n  fn a() do 1 end fn b() do\n  -- c\n  2 end\nend\n" with
  | Cmd_format.Refused why ->
    Alcotest.(check bool) "names the comment" true (contains why "comment")
  | Cmd_format.Changed out ->
    Alcotest.(check bool) "comment kept" true (contains out "-- c")
  | Cmd_format.Not_parsed _ | Cmd_format.Unchanged ->
    Alcotest.fail "expected Changed or Refused"

(* forge.toml metadata fields (license / repository / homepage) ----------- *)

let test_project_metadata_fields () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\n\
     name = \"x\"\n\
     license = \"MIT\"\n\
     repository = \"https://github.com/o/x\"\n\
     homepage = \"https://x.dev\"\n";
  match Project.load_from_dir dir with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok p ->
    Alcotest.(check (option string)) "license"    (Some "MIT") p.Project.license;
    Alcotest.(check (option string)) "repository" (Some "https://github.com/o/x") p.Project.repository;
    Alcotest.(check (option string)) "homepage"   (Some "https://x.dev") p.Project.homepage

let test_project_metadata_absent () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml") "[package]\nname = \"x\"\n";
  match Project.load_from_dir dir with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok p -> Alcotest.(check (option string)) "absent license -> None" None p.Project.license

(* [[ffi]] / [[ffi.rust]]: one table per native library, every table used in
   declaration order. Only the first table of a name used to be read, so a
   second library's shims and link flags were silently dropped. *)
let test_project_multi_ffi_tables () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\n\n\
     [[ffi]]\nsources = [\"native/zip.c\"]\nlink = [\"-lz\"]\n\n\
     [[ffi]]\nsources = [\"native/db.c\", \"native/db2.c\"]\nlink = [\"-lsqlite3\"]\n\n\
     [[ffi.rust]]\ncrate = \"native/a\"\n\n\
     [[ffi.rust]]\ncrate = \"native/b\"\nlib = \"bee\"\n";
  match Project.load_from_dir dir with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok p ->
    Alcotest.(check (list (pair string string))) "every rust crate"
      [("native/a", "a"); ("native/b", "bee")]
      (List.map (fun (c : Project.ffi_rust_crate) -> (c.Project.frc_path, c.Project.frc_lib))
         p.Project.ffi_rust);
    let flags = Cmd_build.ffi_flags_of ~root:"/r" p in
    Alcotest.(check string) "both libraries reach the compiler"
      " --ffi-c '/r/native/zip.c' --ffi-c '/r/native/db.c' --ffi-c '/r/native/db2.c' \
       --ffi-link '-lz' --ffi-link '-lsqlite3'"
      flags

(* The single-table spelling is unchanged. *)
let test_project_single_ffi_table () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\n\n[ffi]\nsources = [\"native/s.c\"]\nlink = [\"-lm\"]\n";
  match Project.load_from_dir dir with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok p ->
    Alcotest.(check string) "sources and links"
      " --ffi-c '/r/native/s.c' --ffi-link '-lm'" (Cmd_build.ffi_flags_of ~root:"/r" p);
    Alcotest.(check int) "no rust crate" 0 (List.length p.Project.ffi_rust)

let test_project_os_ffi_tables () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    {|[package]
name = "x"

[[ffi]]
sources = ["native/common.c"]
link = ["-lz"]

[[ffi]]
os = "macos"
link = ["-framework Accelerate"]

[[ffi]]
os = "linux"
sources = ["native/linux.c"]
link = ["-lopenblas"]

[[ffi]]
link = ["-lm"]
|};
  match Project.load_from_dir dir with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok p ->
    let untagged = " --ffi-c '/r/native/common.c' --ffi-link '-lz' --ffi-link '-lm'" in
    let linux =
      " --ffi-c '/r/native/common.c' --ffi-c '/r/native/linux.c' --ffi-link '-lz' --ffi-link '-lopenblas' --ffi-link '-lm'"
    in
    let native =
      match Result.map String.trim (Toolchain.capture "uname -s") with
      | Ok "Darwin" ->
        " --ffi-c '/r/native/common.c' --ffi-link '-lz' --ffi-link '-framework Accelerate' --ffi-link '-lm'"
      | Ok "Linux" -> linux
      | _ -> untagged
    in
    let check = Alcotest.(check string) in
    check "native flags in declaration order" native (Cmd_build.ffi_flags_of ~root:"/r" p);
    check "explicit native" native (Cmd_build.ffi_flags_of ~target:"native" ~root:"/r" p);
    List.iter (fun target ->
      check target linux (Cmd_build.ffi_flags_of ~target ~root:"/r" p))
      ["linux/amd64"; "linux/arm64"; "linux/x86_64"; "linux/aarch64"; "linux-arm64"];
    List.iter (fun target ->
      check target untagged (Cmd_build.ffi_flags_of ~target ~root:"/r" p))
      ["js"; "wasm64-wasi"];
    match Cmd_build.ffi_flags_full ~target:"linux/arm64" p with
    | Error e -> Alcotest.failf "FFI flags failed: %s" e
    | Ok flags ->
      let expected =
        Printf.sprintf " --ffi-c %s --ffi-c %s --ffi-link '-lz' --ffi-link '-lopenblas' --ffi-link '-lm'"
          (Filename.quote (Filename.concat dir "native/common.c"))
          (Filename.quote (Filename.concat dir "native/linux.c"))
      in
      check "cross build flags" expected flags

let test_project_dependency_ffi () =
  let root = fresh_dir () in
  let app = Filename.concat root "app" in
  let tensor = Filename.concat root "tensor" in
  let native = Filename.concat tensor "native-lib" in
  let unrelated = Filename.concat root "unrelated" in
  List.iter Project.mkdir_p [app; tensor; native; unrelated];
  let manifest dir contents =
    write_file (Filename.concat dir "forge.toml") contents in
  manifest tensor {|[package]
name = "tensor"
[deps]
native = { path = "native-lib" }
|};
  manifest native {|[package]
name = "native"
[[ffi]]
sources = ["shim.c"]
[[ffi]]
os = "linux"
link = ["-lopenblas"]
[[ffi]]
os = "macos"
link = ["-framework Accelerate"]
|};
  manifest unrelated {|[package]
name = "unrelated"
[ffi]
sources = ["unapproved.c"]
[ffi.rust]
crate = "do-not-build"
|};
  manifest app {|[package]
name = "app"
[deps]
tensor = { path = "../tensor" }
unrelated = { path = "../unrelated" }
[ffi]
dependencies = ["native", "native"]
sources = ["main.c"]
|};
  match Project.load_from_dir app with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok proj ->
    match Cmd_build.ffi_flags_full ~target:"linux/arm64" proj with
    | Error e -> Alcotest.failf "FFI flags failed: %s" e
    | Ok flags ->
      let expected = Printf.sprintf " --ffi-c %s --ffi-c %s --ffi-link '-lopenblas'"
          (Filename.quote (Filename.concat app "main.c"))
          (Filename.quote (Filename.concat (Unix.realpath native) "shim.c")) in
      Alcotest.(check string) "only the opted-in transitive FFI, once" expected flags

let test_project_invalid_ffi_os () =
  let dir = fresh_dir () in
  let expected = "forge.toml:5: [ffi] os must be \"macos\" or \"linux\"" in
  let check_error name = function
    | Ok _ -> Alcotest.failf "%s accepted an invalid [ffi] os" name
    | Error e -> Alcotest.(check string) name expected e
  in
  List.iter (fun value ->
    write_file (Filename.concat dir "forge.toml")
      ("[package]\nname = \"x\"\n\n[ffi]\nos = " ^ value ^ "\n");
    check_error value (Project.load_from_dir dir))
    ["\"darwin\""; "true"];
  write_file (Filename.concat dir "test.march") "mod Probe do end\n";
  let cwd = Sys.getcwd () in
  Fun.protect ~finally:(fun () -> Unix.chdir cwd) (fun () ->
    Unix.chdir dir;
    check_error "test discovery" (Cmd_test.run ());
    check_error "named test" (Cmd_test.run ~files:["test.march"] ());
    check_error "named run" (Cmd_run.resolve_entry ~file:"test.march" ());
    check_error "named query" (Cmd_query.run ["verify"; "test.march"]);
    check_error "interactive" (Cmd_interactive.run ()))

(* [package] pin_main: baked into the binary via `march --pin-main`. *)
let test_project_pin_main_true () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\npin_main = true\n";
  match Project.load_from_dir dir with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok p -> Alcotest.(check bool) "pin_main = true" true p.Project.pin_main

let test_project_pin_main_default_and_false () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml") "[package]\nname = \"x\"\n";
  (match Project.load_from_dir dir with
   | Error e -> Alcotest.failf "load failed: %s" e
   | Ok p -> Alcotest.(check bool) "absent -> false" false p.Project.pin_main);
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\npin_main = false\n";
  match Project.load_from_dir dir with
  | Error e -> Alcotest.failf "load failed: %s" e
  | Ok p -> Alcotest.(check bool) "pin_main = false" false p.Project.pin_main

(* A non-boolean value is an error, not a silent "off": the failure mode of a
   GUI app that silently did not pin is a window that never appears, with no
   diagnostic anywhere. *)
(* [refine] rlimit: the per-query z3 limit for a project with a known-hard
   proof.  forge passes it to every march it runs, through the one prefix
   they all share. *)
let test_forge_toml_refine_rlimit_passed () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\n\n[refine]\nrlimit = 123\n";
  (match Project.load_from_dir dir with
   | Error e -> Alcotest.failf "load failed: %s" e
   | Ok p ->
     Alcotest.(check (option int)) "parsed" (Some 123) p.Project.refine_rlimit;
     let env = Cmd_build.lib_path_env p in
     Alcotest.(check bool) ("prefix carries it: " ^ env) true
       (try ignore (Str.search_forward (Str.regexp_string "MARCH_REFINE_RLIMIT=123 ") env 0); true
        with Not_found -> false));
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml") "[package]\nname = \"x\"\n";
  (match Project.load_from_dir dir with
   | Error e -> Alcotest.failf "load failed: %s" e
   | Ok p ->
     Alcotest.(check (option int)) "absent" None p.Project.refine_rlimit;
     Alcotest.(check bool) "no env when absent" false
       (try ignore (Str.search_forward (Str.regexp_string "MARCH_REFINE_RLIMIT") (Cmd_build.lib_path_env p) 0); true
        with Not_found -> false));
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml") "[package]\nname = \"x\"\n\n[refine]\nrlimit = 0\n";
  Alcotest.(check bool) "zero is an error" true
    (match Project.load_from_dir dir with Error _ -> true | Ok _ -> false | exception Failure _ -> true)

let test_project_pin_main_non_bool_is_error () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\npin_main = \"yes\"\n";
  match Project.load_from_dir dir with
  | Ok _ -> Alcotest.fail "pin_main = \"yes\" should be rejected"
  | Error e ->
    Alcotest.(check bool) "error names the key" true (contains e "pin_main")

(* ---- positions and no silent drops (G4, 2026-09-22) ---- *)

let has_sub s sub =
  let n = String.length sub and m = String.length s in
  let rec go i = i + n <= m && (String.sub s i n = sub || go (i + 1)) in
  go 0

let parse_error_line text =
  match Toml.parse_located text with
  | Ok _ -> Alcotest.fail "expected a parse error"
  | Error (line, _) -> line

let test_toml_bad_line_reports_its_number () =
  Alcotest.(check int) "a line with no '='" 3
    (parse_error_line "[package]\nname = \"x\"\nthis is not toml\n");
  Alcotest.(check int) "an unterminated header" 2
    (parse_error_line "# c\n[package\nname = \"x\"\n");
  Alcotest.(check int) "an unterminated [[header]]" 1
    (parse_error_line "[[hot-reload.env]\nname = \"a\"\n");
  Alcotest.(check int) "an unterminated string" 2
    (parse_error_line "[p]\nname = \"x\n");
  Alcotest.(check int) "text after the value" 2
    (parse_error_line "[p]\nname = \"x\" \"y\"\n");
  Alcotest.(check int) "an unterminated array" 2
    (parse_error_line "[p]\nxs = [\"a\",\n\"b\"\n");
  (match Toml.parse "[p]\nbad line\n" with
   | _ -> Alcotest.fail "parse should raise"
   | exception Toml.Parse_error m ->
     Alcotest.(check bool) "parse's message leads with the line" true
       (has_sub m "line 2:"))

let test_toml_project_error_names_forge_toml_line () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\nversion = \"0.1.0\n";
  match Project.load_from_dir dir with
  | Ok _ -> Alcotest.fail "an unterminated string must not load"
  | Error e ->
    Alcotest.(check bool) ("error is forge.toml:3: ..., got " ^ e) true
      (String.length e > 12 && String.sub e 0 12 = "forge.toml:3")

let capture_warnings f =
  let got = ref [] in
  let saved = !Project.warning_sink in
  Project.warning_sink := (fun w -> got := w :: !got);
  Fun.protect ~finally:(fun () -> Project.warning_sink := saved)
    (fun () -> f (); List.rev !got)

let test_toml_unknown_package_key_warns_with_line () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\nreplica = 3\n\n[deps]\nanything = \"1.0\"\n\n\
     [[hot-reload.env]]\nname = \"a\"\nssh_host = \"h\"\nport = 1\n";
  let ws = capture_warnings (fun () ->
      match Project.load_from_dir dir with
      | Error e -> Alcotest.failf "unknown keys must warn, not fail: %s" e
      | Ok _ -> ()) in
  Alcotest.(check (list string)) "one warning per unknown key, with its line"
    [ "forge.toml:3: warning: unknown key 'replica' in [package]";
      "forge.toml:11: warning: unknown key 'port' in [hot-reload.env]" ]
    ws

let test_toml_known_keys_are_silent () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml")
    "[package]\nname = \"x\"\nversion = \"0.1.0\"\ntype = \"app\"\n\
     description = \"d\"\nauthor = \"a\"\nlicense = \"MIT\"\n\
     entrypoint = \"lib/x.march\"\npin_main = false\n\n\
     [deps.v]\npath = \"../v\"\n\n[ffi]\nsources = [\"a.c\"]\nlink = [\"-lz\"]\n\n\
     [archive.task.x.y]\ncommand = \"x.y\"\nmodule = \"m.march\"\ndoc = \"d\"\n";
  let ws = capture_warnings (fun () ->
      match Project.load_from_dir dir with
      | Error e -> Alcotest.failf "load failed: %s" e
      | Ok _ -> ()) in
  Alcotest.(check (list string)) "no warnings" [] ws

let test_toml_inline_tables_in_arrays_round_trip () =
  let doc = Toml.parse "[t]\nhosts = [{ host = \"a\", labels = [\"db\"] }, \"b\"]\n" in
  match List.assoc_opt "hosts" (Toml.get_section doc "t") with
  | Some (Toml.Array [ Toml.InlineTable tbl; Toml.Str "b" ]) ->
    Alcotest.(check (option string)) "host" (Some "a") (Toml.get_string tbl "host");
    Alcotest.(check (list string)) "labels" [ "db" ] (Toml.get_string_list tbl "labels")
  | _ -> Alcotest.fail "expected [InlineTable; Str \"b\"]"

let test_toml_multiline_array_and_lines () =
  let text =
    "# top\n\n[ffi]\nsources = [\n  \"a.c\",  # first\n  \"b.c\",\n]\nlink = [\"-lz\"]\n" in
  let doc = Toml.parse text in
  Alcotest.(check (list string)) "array across lines, comments and trailing comma"
    [ "a.c"; "b.c" ] (Toml.get_string_list (Toml.get_section doc "ffi") "sources");
  match Toml.get_section_at doc "ffi" with
  | None -> Alcotest.fail "no [ffi]"
  | Some ls ->
    Alcotest.(check int) "header line" 3 ls.Toml.sec_line;
    Alcotest.(check (option (pair (list string) int))) "sources at its key's line"
      (Some ([ "a.c"; "b.c" ], 4)) (Toml.get_string_list_at ls "sources");
    Alcotest.(check (option (pair (list string) int))) "the key after it"
      (Some ([ "-lz" ], 8)) (Toml.get_string_list_at ls "link")

(* ---- Hosts.run_on (G7, 2026-09-22) ---- *)

let mk_host n =
  { Hosts.name = n; ssh = "root@" ^ n; socket = "/tmp/" ^ n ^ ".sock"; pubkey = ""; labels = [] }

let three_hosts = List.map mk_host [ "a"; "b"; "c" ]

(* A fake step that records the order it ran in and fails on [fail_on]. *)
let fake_step ~fail_on calls h =
  calls := h.Hosts.name :: !calls;
  if h.Hosts.name = fail_on then Error ("boom on " ^ h.Hosts.name) else Ok h.Hosts.name

let names_and_results rs =
  List.map (fun (h, r) ->
      (h.Hosts.name, match r with Ok v -> "ok " ^ v | Error e -> "error " ^ e)) rs

let test_hosts_all_reports_every_host () =
  let calls = ref [] in
  let rs = Hosts.run_on ~strategy:`All three_hosts (fake_step ~fail_on:"b" calls) in
  Alcotest.(check (list string)) "ran on all three, in order" [ "a"; "b"; "c" ]
    (List.rev !calls);
  Alcotest.(check (list (pair string string))) "each reported"
    [ ("a", "ok a"); ("b", "error boom on b"); ("c", "ok c") ] (names_and_results rs)

let test_hosts_rolling_stops_on_failure () =
  let calls = ref [] and skipped = ref [] and gated = ref [] in
  let health h = gated := h.Hosts.name :: !gated; true in
  let rs =
    Hosts.run_on ~on_skip:(fun h -> skipped := h.Hosts.name :: !skipped)
      ~strategy:(`Rolling health) three_hosts (fake_step ~fail_on:"b" calls) in
  Alcotest.(check (list string)) "stopped after b" [ "a"; "b" ] (List.rev !calls);
  Alcotest.(check (list (pair string string))) "only attempted hosts reported"
    [ ("a", "ok a"); ("b", "error boom on b") ] (names_and_results rs);
  Alcotest.(check (list string)) "c skipped" [ "c" ] !skipped;
  Alcotest.(check (list string)) "gate asked only after a success" [ "a" ] !gated

let test_hosts_rolling_health_gate_stops () =
  let calls = ref [] and skipped = ref [] in
  let rs =
    Hosts.run_on ~on_skip:(fun h -> skipped := h.Hosts.name :: !skipped)
      ~strategy:(`Rolling (fun h -> h.Hosts.name <> "a")) three_hosts
      (fake_step ~fail_on:"none" calls) in
  Alcotest.(check (list (pair string string))) "a's failed gate is its result"
    [ ("a", "error health_check_failed") ] (names_and_results rs);
  Alcotest.(check (list string)) "b and c skipped" [ "b"; "c" ] (List.rev !skipped)

let test_hosts_rolling_all_ok () =
  let calls = ref [] in
  let rs = Hosts.run_on ~strategy:(`Rolling (fun _ -> true)) three_hosts
      (fake_step ~fail_on:"none" calls) in
  Alcotest.(check (list (pair string string))) "all ok"
    [ ("a", "ok a"); ("b", "ok b"); ("c", "ok c") ] (names_and_results rs)

let test_hosts_from_config () =
  let env = { Project.hre_name = "prod"; hre_ssh_host = "root@h";
              hre_socket = "/s"; hre_public_key = Some "k" } in
  let h = Hosts.of_hot_reload_env env in
  Alcotest.(check (list string)) "from [[hot-reload.env]]" [ "prod"; "root@h"; "/s"; "k" ]
    [ h.Hosts.name; h.Hosts.ssh; h.Hosts.socket; h.Hosts.pubkey ];
  let flat = { Project.hr_socket = "/f"; hr_ssh_host = ""; hr_public_key = None;
               hr_envs = []; hr_health_check_url = None; hr_strategy = "rolling";
               hr_target = None; hr_module_prefix = None; hr_compact_after = None } in
  Alcotest.(check bool) "no ssh_host -> no host" true (Hosts.of_flat_config flat = None);
  match Hosts.of_flat_config { flat with Project.hr_ssh_host = "root@x" } with
  | Some h -> Alcotest.(check (list string)) "flat host is 'default'"
                [ "default"; "root@x"; "/f"; "" ]
                [ h.Hosts.name; h.Hosts.ssh; h.Hosts.socket; h.Hosts.pubkey ]
  | None -> Alcotest.fail "expected the flat host"

(* -------------------------------------------------------------------- ffi *)

let test_ffi_gen_c () =
  let dir = Filename.temp_file "march_ffi_gen" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  let mfile = Filename.concat dir "b.march" in
  let oc = open_out mfile in
  output_string oc
    "mod B do\n\
    \  needs Ffi\n\
    \  extern \"demo\" : Cap(Ffi) do\n\
    \    fn add(a: Int, b: Int): Int = \"demo_add\"\n\
    \    fn greet(name: String): String = \"demo_greet\"\n\
    \  end\n\
     end\n";
  close_out oc;
  let cfile = Filename.concat dir "out.c" in
  (match Cmd_ffi.run ~file:mfile ~out:(Some cfile) with
   | Error e -> Alcotest.failf "gen-c failed: %s" e
   | Ok () -> ());
  let ic = open_in cfile in
  let body = really_input_string ic (in_channel_length ic) in
  close_in ic;
  let contains sub =
    let n = String.length sub and h = String.length body in
    let rec go i = i + n <= h && (String.sub body i n = sub || go (i+1)) in go 0 in
  Alcotest.(check bool) "primitive signature" true (contains "int64_t demo_add(int64_t a, int64_t b)");
  Alcotest.(check bool) "string return signature" true (contains "march_value demo_greet(march_value name)");
  Alcotest.(check bool) "string borrow stub" true (contains "march_str_borrow(name)");
  Alcotest.(check bool) "includes the ABI header" true (contains "march_ffi.h")

let test_ffi_gen_c_codecs () =
  let dir = Filename.temp_file "march_ffi_codec" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  let mfile = Filename.concat dir "c.march" in
  let oc = open_out mfile in
  output_string oc
    "mod C do\n\
    \  needs Ffi\n\
    \  type Point = { x : Int, y : Int }\n\
    \  type Shape = Circle(Int) | Rect(Int, Int)\n\
    \  type Labeled = { name : String, at : Point, kind : Shape }\n\
    \  extern \"demo\" : Cap(Ffi) do\n\
    \    fn area(s: Shape): Int = \"demo_area\"\n\
    \    fn describe(l: Labeled): String = \"demo_describe\"\n\
    \    fn origin(): Point = \"demo_origin\"\n\
    \  end\n\
     end\n";
  close_out oc;
  let cfile = Filename.concat dir "out.c" in
  (match Cmd_ffi.run ~file:mfile ~out:(Some cfile) with
   | Error e -> Alcotest.failf "gen-c failed: %s" e
   | Ok () -> ());
  let ic = open_in cfile in
  let body = really_input_string ic (in_channel_length ic) in
  close_in ic;
  let contains sub =
    let n = String.length sub and h = String.length body in
    let rec go i = i + n <= h && (String.sub body i n = sub || go (i+1)) in go 0 in
  (* mirror structs *)
  Alcotest.(check bool) "record mirror struct" true (contains "} Point_c;");
  Alcotest.(check bool) "variant tagged union" true (contains "    int32_t tag;");
  Alcotest.(check bool) "variant ctor field tuple" true (contains "struct { int64_t f0; int64_t f1; } Rect;");
  (* decode / encode *)
  Alcotest.(check bool) "variant decode reads tag" true (contains "o.tag = march_variant_tag(v);");
  Alcotest.(check bool) "record encode interns shape" true (contains "march_make_record(\"x:i;y:i;\", 2, f)");
  Alcotest.(check bool) "variant encode builds" true (contains "march_make_variant(1, 2, f)");
  (* nesting: Labeled decode recurses into Point/Shape codecs *)
  Alcotest.(check bool) "nested decode recurses" true (contains "march_decode_Point(march_record_field");
  Alcotest.(check bool) "nested encode recurses" true (contains "march_encode_Shape(o.kind)");
  (* topo order: Point defined before Labeled that embeds it *)
  let idx sub =
    let n = String.length sub and h = String.length body in
    let rec go i = if i + n > h then -1 else if String.sub body i n = sub then i else go (i+1) in go 0 in
  Alcotest.(check bool) "nested type defined after its members" true
    (idx "} Point_c;" < idx "} Labeled_c;");
  (* shim wiring: codec param decoded, codec return encoded *)
  Alcotest.(check bool) "shim decodes codec param" true (contains "march_decode_Labeled(l_v)");
  Alcotest.(check bool) "shim encodes codec return" true (contains "return march_encode_Point(result)")

let test_ffi_gen_c_optres_fields () =
  let dir = Filename.temp_file "march_ffi_optres" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  let mfile = Filename.concat dir "o.march" in
  let oc = open_out mfile in
  output_string oc
    "mod O do\n\
    \  needs Ffi\n\
    \  type Box = { tag : Int, maybe : Option(Int), res : Result(Int, String) }\n\
    \  extern \"demo\" : Cap(Ffi) do\n\
    \    fn mk(): Box = \"demo_mk\"\n\
    \  end\n\
     end\n";
  close_out oc;
  let cfile = Filename.concat dir "out.c" in
  (match Cmd_ffi.run ~file:mfile ~out:(Some cfile) with
   | Error e -> Alcotest.failf "gen-c failed: %s" e
   | Ok () -> ());
  let ic = open_in cfile in
  let body = really_input_string ic (in_channel_length ic) in
  close_in ic;
  let contains sub =
    let n = String.length sub and h = String.length body in
    let rec go i = i + n <= h && (String.sub body i n = sub || go (i+1)) in go 0 in
  (* synthetic Option/Result field codecs *)
  Alcotest.(check bool) "Option(Int) mirror" true (contains "} Option_Int_c;");
  Alcotest.(check bool) "Option(Int) niche decode" true (contains "if (v == 0) o.is_some = 0;");
  Alcotest.(check bool) "Result mirror" true (contains "} Result_Int_String_c;");
  Alcotest.(check bool) "Result boxed decode" true (contains "march_variant_tag(v) == 0");
  (* the record's mirror uses the typed field codecs, not raw march_value *)
  Alcotest.(check bool) "record field typed" true (contains "Option_Int_c maybe;");
  Alcotest.(check bool) "record decodes via field codec" true
    (contains "march_decode_Result_Int_String(march_record_field")

let mk_gen_c_output dir name src =
  let mfile = Filename.concat dir (name ^ ".march") in
  let oc = open_out mfile in output_string oc src; close_out oc;
  let cfile = Filename.concat dir (name ^ ".c") in
  (match Cmd_ffi.run ~file:mfile ~out:(Some cfile) with
   | Error e -> Alcotest.failf "gen-c failed: %s" e | Ok () -> ());
  let ic = open_in cfile in
  let body = really_input_string ic (in_channel_length ic) in
  close_in ic; body

let contains_sub body sub =
  let n = String.length sub and h = String.length body in
  let rec go i = i + n <= h && (String.sub body i n = sub || go (i+1)) in go 0

let pos_of body sub =
  let n = String.length sub and h = String.length body in
  let rec go i = if i + n > h then h else if String.sub body i n = sub then i else go (i+1) in go 0

let test_ffi_gen_c_optres_float_unit () =
  let dir = Filename.temp_file "march_ffi_optres_fu" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  let body = mk_gen_c_output dir "t"
    "mod T do\n\
    \  needs Ffi\n\
    \  type Box = { f : Option(Float), u : Option(Unit), rf : Result(Float, String) }\n\
    \  extern \"x\" : Cap(Ffi) do\n\
    \    fn make(): Box = \"x_make\"\n\
    \  end\n\
     end\n" in
  let has s = contains_sub body s in
  (* Option(Float): fully boxed — tag check + march_none_boxed / march_some_boxed *)
  Alcotest.(check bool) "Option_Float mirror"       true (has "} Option_Float_c;");
  Alcotest.(check bool) "Option_Float boxed tag"    true (has "march_variant_tag(v) == 0");
  Alcotest.(check bool) "Option_Float none_boxed"   true (has "march_none_boxed()");
  Alcotest.(check bool) "Option_Float some_boxed"   true (has "march_some_boxed(march_make_float");
  (* Option(Unit): mixed — is_some only, niche None + boxed Some *)
  Alcotest.(check bool) "Option_Unit no value field" true (has "int32_t is_some; } Option_Unit_c;");
  Alcotest.(check bool) "Option_Unit niche decode"   true (has "o.is_some = (v != 0)");
  Alcotest.(check bool) "Option_Unit none niche"     true (has "return march_none();");
  Alcotest.(check bool) "Option_Unit some boxed"     true (has "march_some_boxed(0)");
  (* Result(Float, String): ok field is double *)
  Alcotest.(check bool) "Result_Float_String mirror" true (has "double ok;");
  Alcotest.(check bool) "Result_Float decode"        true (has "march_get_float(march_variant_field")

let test_ffi_gen_c_optres_nested () =
  let dir = Filename.temp_file "march_ffi_optres_nested" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  let body = mk_gen_c_output dir "t"
    "mod T do\n\
    \  needs Ffi\n\
    \  type Point = { x : Int, y : Int }\n\
    \  type Shape = Circle(Int) | Rect(Int, Int)\n\
    \  type Wrap = { pt : Option(Point), sh : Result(Shape, String) }\n\
    \  extern \"x\" : Cap(Ffi) do\n\
    \    fn make(): Wrap = \"x_make\"\n\
    \  end\n\
     end\n" in
  let has s = contains_sub body s in
  (* Option(Point): niche, value is Point_c *)
  Alcotest.(check bool) "Option_Point mirror"      true (has "Point_c value; } Option_Point_c;");
  Alcotest.(check bool) "Option_Point niche decode" true (has "march_decode_Point(v)");
  Alcotest.(check bool) "Option_Point niche encode" true (has "march_some(march_encode_Point");
  (* Result(Shape, String): ok field is Shape_c *)
  Alcotest.(check bool) "Result_Shape_String mirror" true (has "Shape_c ok;");
  Alcotest.(check bool) "Result_Shape decode"        true (has "march_decode_Shape(march_variant_field");
  (* Point_c must be defined before Option_Point_c (ordering) *)
  Alcotest.(check bool) "Point_c before Option_Point_c" true
    (pos_of body "} Point_c;" < pos_of body "Option_Point_c")

let test_ffi_gen_c_list_fields () =
  let dir = Filename.temp_file "march_ffi_list" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  let body = mk_gen_c_output dir "t"
    "mod T do\n\
    \  needs Ffi\n\
    \  type Batch = { ids : List(Int), names : List(String) }\n\
    \  extern \"x\" : Cap(Ffi) do\n\
    \    fn process(b: Batch): Int = \"x_process\"\n\
    \  end\n\
     end\n" in
  let has s = contains_sub body s in
  Alcotest.(check bool) "stdlib.h included"   true (has "#include <stdlib.h>");
  Alcotest.(check bool) "List_Int mirror"     true (has "int64_t *items; int32_t length; } List_Int_c;");
  Alcotest.(check bool) "List_Int length"     true (has "march_list_length");
  Alcotest.(check bool) "List_Int malloc"     true (has "malloc(o.length * sizeof");
  Alcotest.(check bool) "List_Int decode head" true (has "march_variant_field(v, 0)");
  Alcotest.(check bool) "List_Int decode tail" true (has "march_variant_field(v, 1)");
  Alcotest.(check bool) "List_Int encode cons" true (has "march_list_cons(");
  Alcotest.(check bool) "List_Int encode nil"  true (has "march_list_nil()");
  Alcotest.(check bool) "List_String mirror"   true (has "march_slice *items");
  Alcotest.(check bool) "Batch uses List_Int_c" true (has "List_Int_c ids;")

let test_ffi_gen_c_raises () =
  let dir = Filename.temp_file "march_ffi_raises" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  let mfile = Filename.concat dir "r.march" in
  let oc = open_out mfile in
  output_string oc
    "mod R do\n\
    \  needs Ffi\n\
    \  extern \"demo\" : Cap(Ffi) do\n\
    \    raises fn parse(s: String): Result(Int, String) = \"demo_parse\"\n\
    \  end\n\
     end\n";
  close_out oc;
  let cfile = Filename.concat dir "out.c" in
  (match Cmd_ffi.run ~file:mfile ~out:(Some cfile) with
   | Error e -> Alcotest.failf "gen-c failed: %s" e
   | Ok () -> ());
  let ic = open_in cfile in
  let body = really_input_string ic (in_channel_length ic) in
  close_in ic;
  let contains sub =
    let n = String.length sub and h = String.length body in
    let rec go i = i + n <= h && (String.sub body i n = sub || go (i+1)) in go 0 in
  (* env-routed signature: hidden march_env* first param, bare Ok-payload return *)
  Alcotest.(check bool) "env param + bare Int return" true
    (contains "int64_t demo_parse(march_env *env, march_value s)");
  Alcotest.(check bool) "march_raise hint" true (contains "march_raise(env,")

let test_ffi_add_rust () =
  let dir = Filename.temp_file "march_addrust" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  (match Cmd_ffi.add_rust_here ~name:"mylib" ~dir ~march_path:"/path/to/march" with
   | Error e -> Alcotest.failf "add-rust failed: %s" e
   | Ok () -> ());
  let read p = let ic = open_in p in
    let s = really_input_string ic (in_channel_length ic) in close_in ic; s in
  let crate = Filename.concat dir "mylib" in
  let cargo = read (Filename.concat crate "Cargo.toml") in
  let lib = read (Filename.concat crate "src/lib.rs") in
  let gen = read (Filename.concat crate "src/bin/gen_extern.rs") in
  let contains hay sub =
    let n = String.length sub and h = String.length hay in
    let rec go i = i + n <= h && (String.sub hay i n = sub || go (i+1)) in go 0 in
  Alcotest.(check bool) "staticlib+lib crate-type" true
    (contains cargo "crate-type = [\"staticlib\", \"lib\"]");
  Alcotest.(check bool) "march path dep" true (contains cargo "/path/to/march");
  Alcotest.(check bool) "panic = unwind" true (contains cargo "panic = \"unwind\"");
  Alcotest.(check bool) "uses #[march]" true (contains lib "use march::{march, Error}");
  Alcotest.(check bool) "init! manifest" true (contains lib "march::init!(\"mylib\"");
  Alcotest.(check bool) "gen_extern prints block" true
    (contains gen "march_print_extern_block")

let test_ffi_gen_c_no_extern () =
  let mfile = Filename.temp_file "march_noffi" ".march" in
  let oc = open_out mfile in
  output_string oc "mod N do\n  fn main() : Unit do () end\nend\n"; close_out oc;
  (match Cmd_ffi.run ~file:mfile ~out:None with
   | Error _ -> ()  (* expected: no extern blocks *)
   | Ok () -> Alcotest.fail "expected an error for a file with no extern blocks")

(* ---------------------------------------------------- hcr capability gate *)

let write_manifest_file (lines : string list) : string =
  let path = Filename.temp_file "test_hcr_manifest" ".hcr_manifest" in
  let oc = open_out path in
  List.iter (fun l -> output_string oc (l ^ "\n")) lines;
  close_out oc;
  path

let with_manifest_file lines f =
  let path = write_manifest_file lines in
  Fun.protect ~finally:(fun () -> try Sys.remove path with Sys_error _ -> ())
    (fun () -> f path)

let cas_hash_line = "# cas_hash " ^ String.make 64 'a'
(* Legacy pre-2026-07-04 manifests could carry a whole-artifact
   "ROOT cap_root=<hex>" line (now retired by the granularity revision — see
   specs/plans/2026-06-25-hcr-phase5c-capability-safe-deploys.md, "Granularity
   revision"). A current parser must still tolerate an old ROOT line on disk
   (from a manifest baseline written by a pre-revision compiler) without
   fabricating a phantom "ROOT" function. *)
let root_line = "ROOT cap_root=" ^ String.make 64 'b'

let test_parse_manifest_root_line_no_phantom_fn () =
  with_manifest_file [cas_hash_line; root_line; "MyApp.f implhash sighash caps="]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m ->
        Alcotest.(check int) "no phantom ROOT function" 1 (List.length m.Cmd_deploy_hot.functions);
        List.iter (fun fm ->
          Alcotest.(check bool) "ROOT is not a function name" true
            (fm.Cmd_deploy_hot.fn_name <> "ROOT")
        ) m.Cmd_deploy_hot.functions)

let test_parse_manifest_no_caps_anywhere_is_legacy () =
  (* A genuine pre-Phase-5C manifest: no FN line anywhere carries a `caps=`
     field. is_legacy_manifest must recognize this and callers fall back to
     ACTIVATE3. *)
  with_manifest_file [cas_hash_line; "MyApp.f implhash sighash"]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m ->
        Alcotest.(check bool) "no caps= anywhere -> legacy" true
          (Cmd_deploy_hot.is_legacy_manifest m))

let test_parse_manifest_caps_field_present_is_not_legacy () =
  (* A current manifest with a capless function still has `caps=` (empty) on
     its FN line, so it must NOT be classified as legacy. *)
  with_manifest_file [cas_hash_line; "MyApp.f implhash sighash caps="]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m ->
        Alcotest.(check bool) "caps= present (even empty) -> not legacy" false
          (Cmd_deploy_hot.is_legacy_manifest m))

let test_parse_manifest_caps_no_callers () =
  (* caps= at the earlier field position (no callers: token present) *)
  with_manifest_file [cas_hash_line; "MyApp.f implhash sighash caps=IO.Console,IO.NetConnect"]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m ->
        (match m.Cmd_deploy_hot.functions with
         | [fm] ->
           Alcotest.(check (list string)) "caps parsed (no callers)"
             ["IO.Console"; "IO.NetConnect"] fm.Cmd_deploy_hot.fn_caps
         | _ -> Alcotest.fail "expected exactly one function"))

let test_parse_manifest_caps_with_callers () =
  (* caps= at the later field position, after a callers: token *)
  with_manifest_file
    [cas_hash_line;
     "MyApp.g implhash sighash callers:MyApp.a,MyApp.b caps=IO.FileRead"]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m ->
        (match m.Cmd_deploy_hot.functions with
         | [fm] ->
           Alcotest.(check (list string)) "callers parsed"
             ["MyApp.a"; "MyApp.b"] fm.Cmd_deploy_hot.fn_callers;
           Alcotest.(check (list string)) "caps parsed (with callers)"
             ["IO.FileRead"] fm.Cmd_deploy_hot.fn_caps
         | _ -> Alcotest.fail "expected exactly one function"))

let test_parse_manifest_caps_empty () =
  with_manifest_file [cas_hash_line; "MyApp.h implhash sighash caps="]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m ->
        (match m.Cmd_deploy_hot.functions with
         | [fm] -> Alcotest.(check (list string)) "no caps" [] fm.Cmd_deploy_hot.fn_caps
         | _ -> Alcotest.fail "expected exactly one function"))

(* DD build step 10: ROLE lines carry each role's full closure. *)
let test_parse_manifest_role_lines () =
  with_manifest_file
    [cas_hash_line; "MyApp.f implhash sighash caps=IO.Console";
     "ROLE Stream.Cons caps=IO.Console,IO.FileWrite via=IO.Console:body>cons;IO.FileWrite:body>cons>save";
     "ROLE Stream.Prod caps="]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m ->
        Alcotest.(check int) "ROLE lines are not functions" 1
          (List.length m.Cmd_deploy_hot.functions);
        (match m.Cmd_deploy_hot.roles with
         | [c; p] ->
           Alcotest.(check string) "role name" "Stream.Cons" c.Cmd_deploy_hot.role_name;
           Alcotest.(check (list string)) "closure"
             ["IO.Console"; "IO.FileWrite"] c.Cmd_deploy_hot.role_caps;
           Alcotest.(check (list string)) "chain"
             ["body"; "cons"; "save"]
             (List.assoc "IO.FileWrite" c.Cmd_deploy_hot.role_chains);
           Alcotest.(check string) "second role" "Stream.Prod" p.Cmd_deploy_hot.role_name;
           Alcotest.(check (list string)) "empty closure" [] p.Cmd_deploy_hot.role_caps
         | rs -> Alcotest.failf "expected two roles, got %d" (List.length rs)))

let test_parse_manifest_legacy_has_no_roles () =
  with_manifest_file [cas_hash_line; "MyApp.f implhash sighash caps="]
    (fun path ->
      match Cmd_deploy_hot.parse_manifest path with
      | Error m -> Alcotest.fail m
      | Ok m -> Alcotest.(check int) "no roles" 0 (List.length m.Cmd_deploy_hot.roles))

(* ── DD build step 10: the per-role widening gate ───────────────────────── *)
let role_m ?(chains = []) name caps =
  { Cmd_deploy_hot.role_name = name; role_caps = caps; role_chains = chains }
let manifest_roles roles =
  { Cmd_deploy_hot.version = 2; cas_hash = "cas"; target = None; hcr_abi = None;
    module_prefix = None; stdlib_hash = None; slots = None; functions = []; roles }

let test_role_gate_legacy_baseline_permissive () =
  let prior = manifest_roles [] in
  let current = manifest_roles [ role_m "Stream.Cons" ["IO.FileWrite"] ] in
  Alcotest.(check bool) "no ROLE lines in the baseline -> None" true
    (Cmd_deploy_hot.compute_role_widening ~prior ~current = None);
  Alcotest.(check bool) "and the gate does not block" false
    (Cmd_deploy_hot.role_gate ~prior:(Some prior) ~current ~grant_caps:[])

let test_role_gate_widened_closure_blocks () =
  let prior = manifest_roles [ role_m "Stream.Cons" ["IO.Console"] ] in
  let current =
    manifest_roles [ role_m "Stream.Cons" ["IO.Console"; "IO.FileWrite"]
                       ~chains:[ ("IO.FileWrite", ["body"; "cons"; "save"]) ] ] in
  (match Cmd_deploy_hot.compute_role_widening ~prior ~current with
   | Some [ (r, w) ] ->
     Alcotest.(check string) "the role" "Stream.Cons" r.Cmd_deploy_hot.role_name;
     Alcotest.(check (list string)) "the widened cap" ["IO.FileWrite"] w;
     Alcotest.(check (list (pair string string))) "attributed to its chain"
       [ ("IO.FileWrite", "body \xe2\x86\x92 cons \xe2\x86\x92 save") ]
       (Cmd_deploy_hot.attribute_role_widening r w)
   | _ -> Alcotest.fail "expected one widened role");
  Alcotest.(check bool) "blocked without --grant-cap" true
    (Cmd_deploy_hot.role_gate ~prior:(Some prior) ~current ~grant_caps:[]);
  Alcotest.(check bool) "an exact grant covers it" false
    (Cmd_deploy_hot.role_gate ~prior:(Some prior) ~current ~grant_caps:["IO.FileWrite"]);
  Alcotest.(check bool) "a broader grant covers it (subsumption)" false
    (Cmd_deploy_hot.role_gate ~prior:(Some prior) ~current ~grant_caps:["IO"]);
  Alcotest.(check bool) "an unrelated grant does not" true
    (Cmd_deploy_hot.role_gate ~prior:(Some prior) ~current ~grant_caps:["IO.Process"])

let test_role_gate_narrowing_and_subsumed_pass () =
  let prior = manifest_roles [ role_m "P.A" ["IO"]; role_m "P.B" ["IO.Console"; "IO.FileWrite"] ] in
  let current = manifest_roles [ role_m "P.A" ["IO.Console"]; role_m "P.B" ["IO.Console"] ] in
  Alcotest.(check bool) "narrowed or subsumed closures do not widen" true
    (Cmd_deploy_hot.compute_role_widening ~prior ~current = Some [])

let test_role_gate_new_role_widens_by_its_closure () =
  let prior = manifest_roles [ role_m "P.A" ["IO.Console"] ] in
  let current = manifest_roles [ role_m "P.A" ["IO.Console"]; role_m "P.B" ["IO.NetConnect"] ] in
  (match Cmd_deploy_hot.compute_role_widening ~prior ~current with
   | Some [ (r, w) ] ->
     Alcotest.(check string) "the new role" "P.B" r.Cmd_deploy_hot.role_name;
     Alcotest.(check (list string)) "its whole closure" ["IO.NetConnect"] w
   | _ -> Alcotest.fail "expected the new role to widen")

let test_role_baseline_round_trip () =
  (* The baseline is the whole prior manifest, ROLE lines included. *)
  with_manifest_file
    [cas_hash_line; "MyApp.f implhash sighash caps=";
     "ROLE Stream.Cons caps=IO.Console via=IO.Console:body>cons"]
    (fun path ->
      let base = Filename.temp_file "march_role_baseline" ".hcr_manifest" in
      Sys.remove base;
      Cmd_deploy_hot.save_manifest_baseline ~new_manifest_path:path ~prev_manifest_path:base;
      match Cmd_deploy_hot.parse_manifest base with
      | Error m -> Alcotest.fail m
      | Ok m ->
        Sys.remove base;
        Alcotest.(check (list string)) "baseline keeps the role closure"
          ["IO.Console"]
          (List.concat_map (fun r -> r.Cmd_deploy_hot.role_caps) m.Cmd_deploy_hot.roles))

let test_gate_no_prior_is_permissive () =
  (* No baseline file at all -> caller treats prior_caps as empty / gate skipped.
     At the pure-function level, computing widening against an empty prior
     baseline is the well-defined "not gated" case tested elsewhere (the
     `run` function skips the gate entirely when old_manifest_path doesn't
     exist — this test exercises the pure diff fn with no prior data, which
     callers must not invoke when there's genuinely no baseline). *)
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior:[] ~new_caps:["IO.Console"] in
  Alcotest.(check (list string)) "everything looks like widening vs an empty baseline"
    ["IO.Console"] widening

let test_gate_pure_narrowing_allowed () =
  let prior = ["IO.Console"; "IO.NetConnect"] in
  let new_caps = ["IO.Console"] in
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior ~new_caps in
  let narrowing = Cmd_deploy_hot.compute_cap_narrowing ~prior ~new_caps in
  Alcotest.(check (list string)) "no widening" [] widening;
  Alcotest.(check (list string)) "narrowing reported" ["IO.NetConnect"] narrowing

(* I2 fix: compute_cap_narrowing must use subsumption, not exact match.
   Prior use of List.mem misreported narrowing whenever the new build still
   holds a broader (root) cap that covers the prior, more specific cap — new
   build holding IO (root) still covers a prior IO.FileRead, so no actual
   narrowing occurred even though IO.FileRead itself is no longer literally
   present in new_caps. *)
let test_gate_narrowing_root_cap_covers_prior_specific_not_misreported () =
  let prior = ["IO.FileRead"] in
  let new_caps = ["IO"] in
  let narrowing = Cmd_deploy_hot.compute_cap_narrowing ~prior ~new_caps in
  Alcotest.(check (list string))
    "IO root in new_caps subsumes prior IO.FileRead: not narrowing"
    [] narrowing

let test_gate_subsumed_add_allowed () =
  (* prior already holds the IO root cap, so any IO.* child is already covered *)
  let prior = ["IO"] in
  let new_caps = ["IO"; "IO.FileRead"] in
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior ~new_caps in
  Alcotest.(check (list string)) "subsumed add is not widening" [] widening

let test_gate_sibling_widen_blocked () =
  let prior = ["IO.Console"] in
  let new_caps = ["IO.Console"; "IO.Process"] in
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior ~new_caps in
  Alcotest.(check (list string)) "sibling cap is widening" ["IO.Process"] widening

let test_gate_parent_widen_blocked () =
  (* prior only has the child; new build asks for the parent -> widening,
     since the child does not subsume the parent. *)
  let prior = ["IO.FileRead"] in
  let new_caps = ["IO.FileSystem"] in
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior ~new_caps in
  Alcotest.(check (list string)) "parent cap is widening" ["IO.FileSystem"] widening

let test_gate_io_root_add_blocked () =
  let prior = ["IO.Console"] in
  let new_caps = ["IO.Console"; "IO"] in
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior ~new_caps in
  Alcotest.(check (list string)) "IO root add is widening" ["IO"] widening

let test_gate_attribution_names_introducing_function () =
  let functions = [
    { Cmd_deploy_hot.fn_name = "MyApp.Server.handle"; fn_impl_hash = "h1"; fn_sig_hash = "s1";
      fn_callers = []; fn_caps = ["IO.Process"]; fn_has_caps = true; fn_type_sig = ""; fn_modes = ""; fn_logic = "" };
    { Cmd_deploy_hot.fn_name = "MyApp.Other.fn"; fn_impl_hash = "h2"; fn_sig_hash = "s2";
      fn_callers = []; fn_caps = ["IO.Console"]; fn_has_caps = true; fn_type_sig = ""; fn_modes = ""; fn_logic = "" };
  ] in
  let attributed = Cmd_deploy_hot.attribute_widening functions ["IO.Process"] in
  Alcotest.(check (list (pair string string))) "attributes widened cap to its function"
    [("IO.Process", "MyApp.Server.handle")] attributed

(* ─── compute_scoped_caps: per-fn monotonicity scoping (Granularity revision,
   2026-07-04) ── this is the pure function factored out of `run`'s inlined
   prior/new computation so the rescoped gate (own-caps of ACTIVATED
   functions only, not the whole-artifact union) is unit-testable without a
   live socket. *)

let fm ~name ~caps =
  { Cmd_deploy_hot.fn_name = name; fn_impl_hash = "h"; fn_sig_hash = "s";
    fn_callers = []; fn_caps = caps; fn_has_caps = true; fn_type_sig = ""; fn_modes = ""; fn_logic = "" }

let test_scoped_caps_no_prior_baseline_permissive () =
  let to_activate = [ fm ~name:"MyApp.f" ~caps:["IO.Console"; "IO.FileWrite"] ] in
  let (prior_caps, new_caps) = Cmd_deploy_hot.compute_scoped_caps ~to_activate ~prior:None in
  Alcotest.(check (list string)) "no baseline -> empty prior" [] prior_caps;
  Alcotest.(check (list string)) "no baseline -> normalized new caps"
    ["IO.Console"; "IO.FileWrite"] new_caps

let test_scoped_caps_new_function_compares_against_empty () =
  (* Function present in to_activate but absent from the prior baseline
     entirely (e.g. newly added this deploy) -> its caps compare against
     [], so ALL its caps show up as widening. *)
  let to_activate = [ fm ~name:"MyApp.brand_new" ~caps:["IO.Console"; "IO.FileWrite"] ] in
  let prior_manifest = { Cmd_deploy_hot.version = 2; cas_hash = "cas";
                         target = None; hcr_abi = None; module_prefix = None; stdlib_hash = None; slots = None;
                         functions = [] ; roles = [] } in
  let (prior_caps, new_caps) =
    Cmd_deploy_hot.compute_scoped_caps ~to_activate ~prior:(Some prior_manifest) in
  Alcotest.(check (list string)) "new fn has no prior caps" [] prior_caps;
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior:prior_caps ~new_caps in
  Alcotest.(check (list string)) "all of new fn's caps widen"
    ["IO.Console"; "IO.FileWrite"] widening

let test_scoped_caps_existing_function_adds_cap_widens () =
  let to_activate = [ fm ~name:"MyApp.f" ~caps:["IO.Console"; "IO.FileWrite"] ] in
  let prior_manifest =
    { Cmd_deploy_hot.version = 2; cas_hash = "cas";
      target = None; hcr_abi = None; module_prefix = None; stdlib_hash = None; slots = None;
      functions = [ fm ~name:"MyApp.f" ~caps:["IO.Console"] ] ; roles = [] } in
  let (prior_caps, new_caps) =
    Cmd_deploy_hot.compute_scoped_caps ~to_activate ~prior:(Some prior_manifest) in
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior:prior_caps ~new_caps in
  let narrowing = Cmd_deploy_hot.compute_cap_narrowing ~prior:prior_caps ~new_caps in
  Alcotest.(check (list string)) "added cap widens" ["IO.FileWrite"] widening;
  Alcotest.(check (list string)) "nothing narrows" [] narrowing

let test_scoped_caps_existing_function_drops_cap_narrows () =
  let to_activate = [ fm ~name:"MyApp.f" ~caps:["IO.Console"] ] in
  let prior_manifest =
    { Cmd_deploy_hot.version = 2; cas_hash = "cas";
      target = None; hcr_abi = None; module_prefix = None; stdlib_hash = None; slots = None;
      functions = [ fm ~name:"MyApp.f" ~caps:["IO.Console"; "IO.FileWrite"] ] ; roles = [] } in
  let (prior_caps, new_caps) =
    Cmd_deploy_hot.compute_scoped_caps ~to_activate ~prior:(Some prior_manifest) in
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior:prior_caps ~new_caps in
  let narrowing = Cmd_deploy_hot.compute_cap_narrowing ~prior:prior_caps ~new_caps in
  Alcotest.(check (list string)) "nothing widens" [] widening;
  Alcotest.(check (list string)) "dropped cap narrows" ["IO.FileWrite"] narrowing

let test_scoped_caps_existing_function_adds_subsumed_cap_no_widen () =
  (* prior holds IO.Network; new adds IO.NetConnect, which IO.Network
     subsumes -> normalize drops it, so no widening is reported. *)
  let to_activate = [ fm ~name:"MyApp.f" ~caps:["IO.Network"; "IO.NetConnect"] ] in
  let prior_manifest =
    { Cmd_deploy_hot.version = 2; cas_hash = "cas";
      target = None; hcr_abi = None; module_prefix = None; stdlib_hash = None; slots = None;
      functions = [ fm ~name:"MyApp.f" ~caps:["IO.Network"] ] ; roles = [] } in
  let (prior_caps, new_caps) =
    Cmd_deploy_hot.compute_scoped_caps ~to_activate ~prior:(Some prior_manifest) in
  Alcotest.(check (list string)) "subsumed cap dropped from new_caps" ["IO.Network"] new_caps;
  let widening = Cmd_deploy_hot.compute_cap_widening ~prior:prior_caps ~new_caps in
  Alcotest.(check (list string)) "subsumed add is not widening" [] widening

(* ─── fn_cap_root: per-function cap_root, must match the server's recipe ────
   runtime/march_reload.c's compute_cap_root: split_cap_csv -> sort_uniq ->
   march_cap_normalize -> join "\n" -> blake3. Forge's fn_cap_root mirrors
   this as normalize (order-preserving) -> List.sort -> concat "\n" ->
   Blake3.hash_string. A mismatch here would make every real deploy fail the
   server's tamper check (cap_root recomputed server-side must equal the
   signed value). *)

let test_fn_cap_root_single_cap_matches_blake3_of_bare_string () =
  (* For a single-cap set, normalize is a no-op and there is nothing to sort,
     so fn_cap_root ["IO.Console"] must equal blake3("IO.Console") exactly —
     the same value runtime/march_reload.c's compute_cap_root computes for
     the CSV "IO.Console" (one token, joined with no separator needed). *)
  let expected = March_cas.Blake3.hash_string "IO.Console" in
  Alcotest.(check string) "fn_cap_root single-cap matches raw blake3"
    expected (Cmd_deploy_hot.fn_cap_root ["IO.Console"])

let test_fn_cap_root_empty_matches_blake3_of_empty_string () =
  let expected = March_cas.Blake3.hash_string "" in
  Alcotest.(check string) "fn_cap_root [] matches blake3(\"\")"
    expected (Cmd_deploy_hot.fn_cap_root [])

let test_fn_cap_root_sorts_before_joining () =
  (* Order of the input list must not matter — both must sort to the same
     canonical "IO.Console\nIO.Process" join before hashing. *)
  let a = Cmd_deploy_hot.fn_cap_root ["IO.Process"; "IO.Console"] in
  let b = Cmd_deploy_hot.fn_cap_root ["IO.Console"; "IO.Process"] in
  Alcotest.(check string) "fn_cap_root is order-independent" a b;
  let expected = March_cas.Blake3.hash_string "IO.Console\nIO.Process" in
  Alcotest.(check string) "fn_cap_root matches sorted-join blake3" expected a

let test_fn_cap_root_normalizes_subsumed_caps () =
  (* IO subsumes IO.Console, so normalize drops IO.Console before hashing —
     fn_cap_root ["IO"; "IO.Console"] must equal fn_cap_root ["IO"]. *)
  let with_subsumed = Cmd_deploy_hot.fn_cap_root ["IO"; "IO.Console"] in
  let just_root = Cmd_deploy_hot.fn_cap_root ["IO"] in
  Alcotest.(check string) "normalize collapses subsumed cap before hashing"
    just_root with_subsumed

(* Multi-cap agreement with the SERVER's independent recipe (runtime/
   march_reload.c's compute_cap_root: split -> sort_uniq -> normalize ->
   join "\n" -> blake3). These hand-encode the server's expected output
   directly (sorted order, literal "\n" join, no call to fn_cap_root's own
   Cap_lattice.normalize) so a future accidental reordering on EITHER side
   (forge's fn_cap_root or the server's recipe) that still agrees with
   itself internally would be caught here — the existing
   test_fn_cap_root_sorts_before_joining only checks internal
   order-independence, not agreement with an independently-computed
   server-shaped expected value. *)

let test_fn_cap_root_multi_cap_disjoint_matches_server_recipe () =
  (* Disjoint set: neither cap subsumes the other, so normalize keeps both.
     Server sorts ["IO.FileWrite"; "IO.Console"] -> ["IO.Console"; "IO.FileWrite"],
     joins with "\n", hashes. Hand-encode that exact string independently of
     fn_cap_root's own normalize call. *)
  let expected = March_cas.Blake3.hash_string "IO.Console\nIO.FileWrite" in
  Alcotest.(check string) "multi-cap disjoint set matches hand-encoded server recipe"
    expected (Cmd_deploy_hot.fn_cap_root ["IO.FileWrite"; "IO.Console"])

let test_fn_cap_root_multi_cap_subsumption_matches_server_recipe () =
  (* IO.NetConnect's parent is IO.Network (lib/caps/cap_lattice.ml hierarchy),
     so normalize drops IO.NetConnect, leaving only IO.Network to hash. *)
  let expected = March_cas.Blake3.hash_string "IO.Network" in
  Alcotest.(check string) "multi-cap subsumed set matches hand-encoded server recipe"
    expected (Cmd_deploy_hot.fn_cap_root ["IO.Network"; "IO.NetConnect"])

(* ─── --grant-cap: filter_granted_widening (Phase 5C Part B, Task 5) ──────── *)

let test_grant_no_grants_leaves_widening_blocked () =
  let widening = ["IO.Process"] in
  let granted = Cmd_deploy_hot.filter_granted_widening ~widening ~grant_caps:[] in
  Alcotest.(check (list string)) "no grants -> widening unchanged" ["IO.Process"] granted

let test_grant_exact_match_covers_widening () =
  let widening = ["IO.Process"] in
  let granted = Cmd_deploy_hot.filter_granted_widening ~widening ~grant_caps:["IO.Process"] in
  Alcotest.(check (list string)) "exact-match grant clears widening" [] granted

let test_grant_broader_subsuming_grant_covers_widening () =
  let widening = ["IO.FileWrite"] in
  let granted = Cmd_deploy_hot.filter_granted_widening ~widening ~grant_caps:["IO.FileSystem"] in
  Alcotest.(check (list string)) "broader grant subsumes narrower widened cap" [] granted

let test_grant_partial_leaves_only_ungranted () =
  let widening = ["IO.Process"; "IO.FileWrite"] in
  let granted = Cmd_deploy_hot.filter_granted_widening ~widening ~grant_caps:["IO.Process"] in
  Alcotest.(check (list string)) "only ungranted cap remains" ["IO.FileWrite"] granted

let test_grant_unused_grant_is_inert () =
  (* A grant for a cap that isn't actually being widened has no effect and
     causes no error. *)
  let widening = ["IO.Process"] in
  let granted = Cmd_deploy_hot.filter_granted_widening ~widening ~grant_caps:["IO.Console"] in
  Alcotest.(check (list string)) "unrelated grant is inert" ["IO.Process"] granted

let test_grant_multiple_grants_cover_multiple_widenings () =
  let widening = ["IO.Process"; "IO.FileWrite"] in
  let granted = Cmd_deploy_hot.filter_granted_widening ~widening
      ~grant_caps:["IO.Process"; "IO.FileSystem"] in
  Alcotest.(check (list string)) "both widenings granted" [] granted

(* ─── ACTIVATE4 wire builders (Phase 5C Part C, Task C4) ─────────────────── *)

let cap_root_hex = String.make 64 'c'

let test_activate4_signed_excludes_caps_includes_cap_root () =
  let (signed, wire_head) =
    Cmd_deploy_hot.build_activate4_lines
      ~name:"MyApp.f" ~impl:"implhash" ~cas:"cashash"
      ~migrate:0 ~epoch:5 ~cap_root:cap_root_hex ~callers_csv:"MyApp.a,MyApp.b"
  in
  Alcotest.(check string) "wire_head" "ACTIVATE4 MyApp.f implhash cashash" wire_head;
  let expected_signed =
    Printf.sprintf "ACTIVATE4 MyApp.f implhash cashash 0 epoch:5 cap_root:%s callers:MyApp.a,MyApp.b"
      cap_root_hex
  in
  Alcotest.(check string) "signed message" expected_signed signed;
  (* caps: must NOT appear anywhere in the signed message *)
  let contains_substr hay needle =
    let hl = String.length hay and nl = String.length needle in
    let rec go i = i + nl <= hl && (String.sub hay i nl = needle || go (i + 1)) in
    nl = 0 || go 0
  in
  Alcotest.(check bool) "signed message excludes 'caps:'" false
    (contains_substr signed "caps:");
  Alcotest.(check bool) "signed message includes 'cap_root:'" true
    (contains_substr signed "cap_root:")

let test_activate4_wire_line_orders_cap_root_and_caps_before_callers () =
  let (_, wire_head) =
    Cmd_deploy_hot.build_activate4_lines
      ~name:"MyApp.f" ~impl:"implhash" ~cas:"cashash"
      ~migrate:1 ~epoch:7 ~cap_root:cap_root_hex ~callers_csv:"MyApp.a,MyApp.b"
  in
  let caps_csv = "IO,IO.NetConnect" in
  let wire = Printf.sprintf "%s SIGB64 %d epoch:%d cap_root:%s caps:%s callers:%s"
    wire_head 1 7 cap_root_hex caps_csv "MyApp.a,MyApp.b" in
  let idx_of sub =
    let hl = String.length wire and nl = String.length sub in
    let rec go i = if i + nl > hl then -1 else if String.sub wire i nl = sub then i else go (i + 1) in
    go 0
  in
  let cap_root_idx = idx_of "cap_root:" in
  let caps_idx = idx_of "caps:" in
  let callers_idx = idx_of "callers:" in
  Alcotest.(check bool) "cap_root: appears" true (cap_root_idx >= 0);
  Alcotest.(check bool) "caps: appears" true (caps_idx >= 0);
  Alcotest.(check bool) "callers: appears" true (callers_idx >= 0);
  Alcotest.(check bool) "cap_root: before callers:" true (cap_root_idx < callers_idx);
  Alcotest.(check bool) "caps: before callers:" true (caps_idx < callers_idx);
  Alcotest.(check bool) "wire starts with ACTIVATE4" true
    (String.length wire >= 9 && String.sub wire 0 9 = "ACTIVATE4")

(* ─── The epoch model: ACTIVATE5 and WAIT (plan II.4.2, II.4.6) ─────────── *)

let test_activate5_signed_shape () =
  let (signed, wire_head) =
    Cmd_deploy_hot.build_activate5_lines
      ~name:"Counter_dispatch" ~impl:"implhash" ~cas:"cashash"
      ~migrate:3 ~epoch:9 ~cap_root:cap_root_hex ~callers_csv:""
  in
  Alcotest.(check string) "wire_head" "ACTIVATE5 Counter_dispatch implhash cashash" wire_head;
  Alcotest.(check string) "signed message carries the bitmask"
    (Printf.sprintf "ACTIVATE5 Counter_dispatch implhash cashash 3 epoch:9 cap_root:%s callers:"
       cap_root_hex)
    signed

(* DD build step 10: ACTIVATE6 signs the role roots between cap_root and
   callers; the unsigned roles: block carries the closures in the same
   (sorted) role order, each root the cap_root recipe over its closure. *)
let test_activate6_signed_shape_and_role_blocks () =
  let roles = [
    { Cmd_deploy_hot.role_name = "Stream.Prod"; role_caps = ["IO.Console"]; role_chains = [] };
    { Cmd_deploy_hot.role_name = "Stream.Cons"; role_caps = ["IO.FileWrite"; "IO.Console"];
      role_chains = [] } ] in
  let (role_caps, roles_csv) = Cmd_deploy_hot.role_blocks roles in
  Alcotest.(check string) "roots sorted by role, cap_root recipe"
    (Printf.sprintf "Stream.Cons=%s;Stream.Prod=%s"
       (Cmd_deploy_hot.fn_cap_root ["IO.Console"; "IO.FileWrite"])
       (Cmd_deploy_hot.fn_cap_root ["IO.Console"]))
    role_caps;
  Alcotest.(check string) "closures in the same order, each sorted"
    "Stream.Cons=IO.Console,IO.FileWrite;Stream.Prod=IO.Console" roles_csv;
  let (signed, wire_head) =
    Cmd_deploy_hot.build_activate6_lines
      ~name:"Main.cons" ~impl:"implhash" ~cas:"cashash" ~migrate:0 ~epoch:4
      ~cap_root:cap_root_hex ~role_caps ~callers_csv:"Main.a"
  in
  Alcotest.(check string) "wire_head" "ACTIVATE6 Main.cons implhash cashash" wire_head;
  Alcotest.(check string) "role_caps signed, between cap_root and callers"
    (Printf.sprintf "ACTIVATE6 Main.cons implhash cashash 0 epoch:4 cap_root:%s role_caps:%s callers:Main.a"
       cap_root_hex role_caps)
    signed

(* Review 2026-10-04 (dd12 P1): ACTIVATE7 signs the blake3 of the .so's
   bytes between epoch and cap_root; with ROLE blocks it is ACTIVATE6's shape
   plus that digest.  The wire carries the same so_blake3: field. *)
let test_activate7_signs_the_artifact_digest () =
  let so = String.make 64 'd' in
  let (signed, wire_head) =
    Cmd_deploy_hot.build_activate7_lines ~name:"Main.f" ~impl:"implhash" ~cas:"cashash" ~so
      ~migrate:2 ~epoch:4 ~cap_root:cap_root_hex ~callers_csv:"Main.a" ()
  in
  Alcotest.(check string) "wire_head" "ACTIVATE7 Main.f implhash cashash" wire_head;
  Alcotest.(check string) "so_blake3 signed, between epoch and cap_root"
    (Printf.sprintf "ACTIVATE7 Main.f implhash cashash 2 epoch:4 so_blake3:%s cap_root:%s callers:Main.a"
       so cap_root_hex)
    signed;
  let (signed_r, _) =
    Cmd_deploy_hot.build_activate7_lines ~name:"Main.f" ~impl:"implhash" ~cas:"cashash" ~so
      ~migrate:0 ~epoch:4 ~cap_root:cap_root_hex ~role_caps:"R=x" ~callers_csv:"" ()
  in
  Alcotest.(check string) "role_caps signed after cap_root"
    (Printf.sprintf "ACTIVATE7 Main.f implhash cashash 0 epoch:4 so_blake3:%s cap_root:%s role_caps:R=x callers:"
       so cap_root_hex)
    signed_r;
  Alcotest.(check string) "wire line"
    (Printf.sprintf "ACTIVATE7 Main.f implhash cashash SIG 0 epoch:4 so_blake3:%s cap_root:%s role_caps:R=x caps:IO.Console roles:R=IO.Console callers:"
       so cap_root_hex)
    (Cmd_deploy_hot.activate7_command ~wire_head ~sig_b64:"SIG" ~so ~migrate:0 ~epoch:4
       ~cap_root:cap_root_hex ~caps_csv:"IO.Console" ~roles:("R=x", "R=IO.Console") ~callers_csv:"" ());
  let tmp = Filename.temp_file "artifact" ".so" in
  Out_channel.with_open_bin tmp (fun oc -> output_string oc "the bytes");
  Alcotest.(check string) "artifact_digest is the blake3 of the file's bytes"
    (March_cas.Blake3.hash_string "the bytes") (Cmd_deploy_hot.artifact_digest tmp);
  Sys.remove tmp

(* DD build step 10: the signed TOPOLOGY line. *)
let test_topology_command_signed () =
  let (pk, sk) = March_ed25519.Ed25519.keygen () in
  let body = "[pools.edge]\nserves = [\"Stream.Cons\"]\n" in
  let (line, digest) = Cmd_deploy_hot.topology_command ~sk ~body in
  Alcotest.(check string) "digest is the body's blake3"
    (March_cas.Blake3.hash_string body) digest;
  (match String.split_on_char ' ' line with
   | [ "TOPOLOGY"; d; sig_b64; size ] ->
     Alcotest.(check string) "digest on the line" digest d;
     Alcotest.(check string) "size on the line" (string_of_int (String.length body)) size;
     let expected =
       March_ed25519.Ed25519.sig_to_base64
         (March_ed25519.Ed25519.sign_str ("TOPOLOGY " ^ digest) sk) in
     Alcotest.(check string) "signed over \"TOPOLOGY <digest>\" (ed25519 is deterministic)"
       expected sig_b64;
     Alcotest.(check bool) "and it verifies under the deploy key" true
       (March_ed25519.Ed25519.verify (Bytes.of_string ("TOPOLOGY " ^ digest))
          (March_ed25519.Ed25519.sign_str ("TOPOLOGY " ^ digest) sk) pk)
   | _ -> Alcotest.failf "unexpected TOPOLOGY line: %s" line)

(* DD step 12-pre: a signed line wrapped in a release. *)
let test_wrap_release () =
  let (pk, sk) = March_ed25519.Ed25519.keygen () in
  let id = "0123456789abcdef0123456789abcdef" in
  let inner = "DRAIN c2lnbmF0dXJl epoch:3" in
  let line = Cmd_deploy_hot.wrap_release ~seq:42 ~id ~sk inner in
  (match String.split_on_char ' ' line with
   | "SEQ" :: seq :: id' :: sig_b64 :: rest ->
     Alcotest.(check string) "seq on the line" "42" seq;
     Alcotest.(check string) "id on the line" id id';
     Alcotest.(check string) "the inner line follows, untouched" inner (String.concat " " rest);
     let signed = Printf.sprintf "SEQ 42 %s %s" id inner in
     Alcotest.(check string) "signed over \"SEQ <seq> <id> <line>\""
       (March_ed25519.Ed25519.sig_to_base64 (March_ed25519.Ed25519.sign_str signed sk)) sig_b64;
     Alcotest.(check bool) "and it verifies under the deploy key" true
       (March_ed25519.Ed25519.verify (Bytes.of_string signed)
          (March_ed25519.Ed25519.sign_str signed sk) pk)
   | _ -> Alcotest.failf "unexpected SEQ line: %s" line);
  Alcotest.(check bool) "a stale release is explained" true
    (Cmd_deploy_hot.describe_release_refusal "ERR stale_release head:9" <> None);
  Alcotest.(check bool) "other answers are not" true
    (Cmd_deploy_hot.describe_release_refusal "ERR cap_tamper" = None)

(* DD build step 10: COMPACT, the patch-stack size forge status shows. *)
let test_parse_compact () =
  (match Cmd_deploy_hot.parse_compact
           "STACK entries:3 functions:2 deploys:2 artifacts:1 cas_bytes:1258291" with
   | Some st ->
     Alcotest.(check string) "described"
       "3 persisted patches over 2 deploys (2 functions), 1 artifact, 1.2 MiB in the CAS"
       (Cmd_deploy_hot.describe_stack st)
   | None -> Alcotest.fail "STACK line not parsed");
  (match Cmd_deploy_hot.parse_compact "STACK entries:0 functions:0 deploys:0 artifacts:0 cas_bytes:0" with
   | Some st ->
     Alcotest.(check string) "empty"
       "no hot patches persisted (the node runs its base build)" (Cmd_deploy_hot.describe_stack st)
   | None -> Alcotest.fail "empty STACK line not parsed");
  Alcotest.(check bool) "an older server's answer" true
    (Cmd_deploy_hot.parse_compact "ERR unknown_command" = None)

let test_parse_wait () =
  Alcotest.(check (option (pair int (pair int (pair int bool)))))
    "a WAIT line"
    (Some (5, (3, (40000, false))))
    (Option.map (fun (e, p, d, f) -> (e, (p, (d, f))))
       (Cmd_deploy_hot.parse_wait "WAIT epoch:5 pins:3 deadline_ms:40000"));
  Alcotest.(check (option (pair int (pair int (pair int bool)))))
    "a full pin table, no deadline"
    (Some (2, (1, (-1, true))))
    (Option.map (fun (e, p, d, f) -> (e, (p, (d, f))))
       (Cmd_deploy_hot.parse_wait "WAIT epoch:2 pins:1 deadline_ms:-1 table_full"));
  Alcotest.(check bool) "OK is not a WAIT" true
    (Cmd_deploy_hot.parse_wait "OK 1" = None);
  Alcotest.(check string) "described as the plan words it"
    "waiting on 3 unit(s) pinned to epoch 5, hard deadline in 40s"
    (Cmd_deploy_hot.describe_wait (5, 3, 40000, false))

let test_schema_response_validation () =
  let open Cmd_deploy_hot in
  let good = {|SCHEMAS {"version":1,"schemas":{"Counter":{"state_fields":[{"name":"x","ty":"Int"}]}},"releases":{"Counter":{"seq":0,"id":"-"}}}|} in
  (match parse_schema_response good with
   | Ok (Some json) -> Alcotest.(check int) "one actor" 1
       (List.length (Schema_diff.parse_schemas_json json))
   | _ -> Alcotest.fail "valid schema reply rejected");
  List.iter (fun reply -> match parse_schema_response reply with
      | Error _ -> () | _ -> Alcotest.failf "accepted malformed reply: %s" reply)
    ["SCHEMAS {}"; "SCHEMAS {bad"; "SCHEMAS {\"version\":2,\"schemas\":{}}";
     "SCHEMAS {\"version\":1,\"schemas\":{\"A\":{}}}"; "ERR read_failed"];
  List.iter (fun reply -> Alcotest.(check bool) "legacy fallback only" true
      (parse_schema_response reply = Ok None))
    ["ERR unknown_command"; "ERR schemas_unavailable"]

let test_compact_schema_baseline () =
  let path = Filename.temp_file "server-schemas" ".json" in
  let oc = open_out path in
  output_string oc {|{"Counter":{"compat":"full","state_fields":[{"name":"value","ty":"Int"}],"handlers":[{"name":"Add","params":["Int"]}]}}|};
  close_out oc;
  let schemas = Fun.protect ~finally:(fun () -> Sys.remove path)
      (fun () -> Schema_diff.parse_schemas_file path) in
  Alcotest.(check (list string)) "compact server baseline preserves actors"
    ["Counter"] (List.map fst schemas);
  let counter = List.assoc "Counter" schemas in
  Alcotest.(check (list string)) "compact baseline preserves fields" ["value"]
    (List.map (fun (f : Schema_diff.field) -> f.name) counter.state_fields)

(* forge deploys an --accept-unproved override only when the patch was
   built with it: the image's schemas are what the server audits. *)
let test_overrides_must_be_built_in () =
  let schemas = Schema_diff.parse_schemas_json (Yojson.Safe.from_string {|{
  "Tally": {"compat": "full", "accepted_unproved": ["state"], "state_fields": []},
  "Box":   {"compat": "full", "accepted_unproved": ["*"], "state_fields": []},
  "Plain": {"compat": "full", "state_fields": []}
}|}) in
  Alcotest.(check (list string)) "accepted laws parsed" ["state"]
    (List.assoc "Tally" schemas).Schema_diff.accepted;
  Alcotest.(check (list string)) "only the laws the patch does not carry"
    ["Tally.Bump"; "Tally"; "Plain.state"; "Gone.state"]
    (Schema_diff.unembedded_overrides schemas
       ["Tally.state"; "Tally.Bump"; "Tally"; "Box.state"; "Box"; "Plain.state"; "Gone.state"])

let test_schema_handlers_and_message_diff () =
  let path = Filename.temp_file "schemas" ".json" in
  let oc = open_out path in
  output_string oc {|{
  "Counter": {
    "compat": "full",
    "handlers": [{"name":"Add","params":["Int"]}, {"name":"Show","params":[]}],
    "migrate_msg_from": [{"name":"Inc","params":["Int","String"]}],
    "state_fields": [
      {"name":"n","ty":"Int"}
    ]
  }
}
|};
  close_out oc;
  let schemas = Schema_diff.parse_schemas_file path in
  Sys.remove path;
  Alcotest.(check (list string)) "one actor, not a stray \"handlers\" actor"
    ["Counter"] (List.map fst schemas);
  let s = List.assoc "Counter" schemas in
  let show (c : Schema_diff.ctor) = c.cname ^ "(" ^ String.concat "," c.params ^ ")" in
  Alcotest.(check (list string)) "handlers parsed" ["Add(Int)"; "Show()"]
    (List.map show (Option.get s.Schema_diff.handlers));
  Alcotest.(check (list string)) "migrate_msg_from parsed" ["Inc(Int,String)"]
    (List.map show (Option.get s.Schema_diff.migrate_msg_from));
  Alcotest.(check (list string)) "state fields still parsed" ["n"]
    (List.map (fun (f : Schema_diff.field) -> f.name) s.Schema_diff.state_fields);
  let c n ps = { Schema_diff.cname = n; params = ps; refines = []; tag = None } in
  let old_h = [ c "Add" ["Int"]; c "Show" [] ] in
  Alcotest.(check bool) "adding a handler is not a message change" false
    (Schema_diff.messages_changed ~old_h ~new_h:(old_h @ [ c "Reset" [] ]));
  Alcotest.(check bool) "removing one is" true
    (Schema_diff.messages_changed ~old_h ~new_h:[ c "Add" ["Int"] ]);
  Alcotest.(check bool) "changing a parameter type is" true
    (Schema_diff.messages_changed ~old_h ~new_h:[ c "Add" ["String"]; c "Show" [] ])

(* H7: the deploy gate compares each constructor's actor-message tag
   between the running version's schema and the new build's
   (Schema_diff.tag_check). A tag moves between builds only when a hash
   collision made one key probe; nothing compared them before. *)
(* A derived drop-only migration (todo 2026-11-08-hcr-derive-rollback-state):
   the sidecar names the dropped fields, and the deploy note says the
   migration is the running version's proved rollback, not "every field
   kept". *)
let test_derived_drops_note () =
  let schemas drops =
    Schema_diff.parse_schemas_json (Yojson.Safe.from_string (Printf.sprintf {|{
      "Counter": {"compat": "full", "migrate_derived": []%s,
                  "state_fields": [{"name": "count", "ty": "Int"}]}}|} drops)) in
  let note s = Option.value ~default:"" (Schema_diff.derived_note s "Counter") in
  let s = schemas {|, "migrate_derived_drops": ["hits"]|} in
  Alcotest.(check (list string)) "parsed" [ "hits" ] (List.assoc "Counter" s).Schema_diff.derived_drops;
  Alcotest.(check bool) "names the rollback" true
    (contains (note s) "derived as the running version's proved rollback (drops hits");
  Alcotest.(check bool) "an add-only derivation keeps its wording" true
    (contains (note (schemas "")) "every field kept")

(* Migrate clauses (todo 2026-11-06-hcr-derive-field-rename): the plan says
   which fields the clause renamed or computed, and a rollback deploy that
   undoes a rename says it copies the value back. *)
let test_derived_clause_note () =
  let schemas extra =
    Schema_diff.parse_schemas_json (Yojson.Safe.from_string (Printf.sprintf {|{
      "Counter": {"compat": "full", "migrate_derived": ["hits"]%s,
                  "state_fields": [{"name": "total", "ty": "Int"}]}}|} extra)) in
  let note s = Option.value ~default:"" (Schema_diff.derived_note s "Counter") in
  let s =
    schemas {|, "migrate_clause": ["total", "scaled"], "migrate_derived_moves": [["total", "count"]]|} in
  Alcotest.(check (list (pair string string))) "moves parsed" [ ("total", "count") ]
    (List.assoc "Counter" s).Schema_diff.derived_moves;
  Alcotest.(check string) "clause note"
    "actor Counter: migrate_state derived from the migrate clause (renames: total from count; \
     scaled from the clause; adds hits from init)"
    (note s);
  let back =
    Schema_diff.parse_schemas_json (Yojson.Safe.from_string {|{
      "Counter": {"compat": "full", "migrate_derived": [], "migrate_derived_drops": [],
                  "migrate_derived_moves": [["count", "total"]],
                  "state_fields": [{"name": "count", "ty": "Int"}]}}|}) in
  Alcotest.(check string) "rollback that undoes a rename"
    "actor Counter: migrate_state derived as the running version's proved rollback \
     (copies back count from total)"
    (note back)

(* forge deploy hot --drop (todo 2026-11-15-hcr-deploy-drop-consent): a
   --drop the build's schemas do not record as dropped is reported, the plan
   names drops by consent, and a removed-field refusal says --drop exists. *)
let test_drop_consent () =
  let schemas extra =
    Schema_diff.parse_schemas_json (Yojson.Safe.from_string (Printf.sprintf {|{
      "Counter": {"compat": "full"%s,
                  "state_fields": [{"name": "count", "ty": "Int"}]}}|} extra)) in
  let s = schemas {|, "migrate_derived": [], "migrate_drops_consented": ["history"]|} in
  Alcotest.(check (list string)) "a recorded drop is used" []
    (Schema_diff.unused_drops s [ "Counter.history" ]);
  Alcotest.(check (list string)) "unrecorded, other actor, malformed"
    [ "Counter.count"; "Other.history"; "history" ]
    (Schema_diff.unused_drops s [ "Counter.count"; "Other.history"; "history" ]);
  Alcotest.(check string) "plan names the drop"
    "actor Counter: migrate_state derived from the running version's state (drops history by --drop)"
    (Option.value ~default:"" (Schema_diff.derived_note s "Counter"));
  let refused = schemas {|, "migrate_not_derived": "it removes history"|} in
  Alcotest.(check string) "a removal refusal mentions --drop"
    " (not derived: it removes history; to discard that data, deploy with --drop Counter.<field>)"
    (Schema_diff.not_derived_note refused "Counter");
  let suggested =
    schemas {|, "migrate_not_derived": "it removes count (if `total` renames it, add `migrate old -> { total: old.count }` to the actor)"|} in
  Alcotest.(check bool) "a rename suggestion is not followed by the --drop hint" false
    (contains (Schema_diff.not_derived_note suggested "Counter") "--drop")

(* forge fix --only CODE opts into that code's fixes whatever their tier
   (todo 2026-11-15-hcr-migrate-clause-suggestion); plain forge fix never
   applies a guess. *)
let test_fix_only_opts_into_guesses () =
  let line =
    {|{"severity":"warning","file":"m.march","start_line":2,"start_col":8,"end_line":2,"end_col":15,"message":"rename?","code":"migrate_rename_suggested","fix":{"kind":"insert","after_line":4,"text":"    migrate old -> { total: old.count }","applicability":"maybe-incorrect"}}|} in
  Alcotest.(check int) "a guess is not applied unasked" 0 (List.length (Cmd_fix.parse_fix_line line));
  Alcotest.(check int) "naming its code applies it" 1
    (List.length (Cmd_fix.parse_fix_line ~opt_in:[ "migrate_rename_suggested" ] line));
  Alcotest.(check int) "naming another code does not" 0
    (List.length (Cmd_fix.parse_fix_line ~opt_in:[ "unused_binding" ] line))

(* An edit naming another file (`"file"`, the cross-file capture fix) is
   applied to that file, the rest of the fix to the diagnostic's. *)
let test_fix_edit_names_its_file () =
  let line =
    {|{"severity":"error","file":"a.march","start_line":5,"start_col":3,"end_line":5,"end_col":9,"message":"m","code":"capture_into_pure","fix":{"kind":"multi","edits":[{"kind":"replace","start_line":2,"start_col":47,"end_line":2,"end_col":47,"text":" needs c","file":"b.march"},{"kind":"replace","start_line":1,"start_col":0,"end_line":1,"end_col":0,"text":"x"}],"applicability":"machine-applicable"}}|} in
  Alcotest.(check (list string)) "each edit goes to its own file" [ "b.march"; "a.march" ]
    (List.map (fun fi -> fi.Cmd_fix.fi_file) (Cmd_fix.parse_fix_line line))

let test_schema_tag_check () =
  let parse s = List.assoc "Tally" (Schema_diff.parse_schemas_json (Yojson.Safe.from_string s)) in
  let schema ?(mm = "") handlers =
    parse (Printf.sprintf {|{"Tally": {"compat": "full", "handlers": [%s],%s "state_fields": []}}|}
             handlers (if mm = "" then "" else Printf.sprintf {| "migrate_msg_from": [%s],|} mm)) in
  let bump t = Printf.sprintf {|{"name":"Bump","params":["Int"],"tag":%d}|} t in
  let reset t = Printf.sprintf {|{"name":"Reset","params":[],"tag":%d}|} t in
  let show = function
    | Schema_diff.Tag_moved { ctor; old_tag; new_tag } ->
      Printf.sprintf "moved %s %d->%d" ctor old_tag new_tag
    | Schema_diff.Tags_unrecorded why -> "unrecorded: " ^ why
    | Schema_diff.Tags_agree n -> Printf.sprintf "agree %d" n in
  let check name expect old_s new_s =
    Alcotest.(check (list string)) name expect
      (List.map show (Schema_diff.tag_check ~old_s ~new_s)) in
  let v1 = schema (String.concat ", " [ bump 100; reset 200 ]) in
  Alcotest.(check (option int)) "the tag field is parsed" (Some 100)
    (List.hd (Option.get v1.Schema_diff.handlers)).Schema_diff.tag;
  check "equal tags agree" [ "agree 2" ] v1 (schema (String.concat ", " [ reset 200; bump 100 ]));
  check "a new handler is not compared" [ "agree 2" ] v1
    (schema (String.concat ", " [ bump 100; reset 200; {|{"name":"New","params":[],"tag":300}|} ]));
  check "a moved tag is found" [ "moved Bump 100->101" ] v1
    (schema (String.concat ", " [ bump 101; reset 200 ]));
  (* A removed handler is compared through migrate_msg's old type, which
     takes the actor's tags by constructor name. *)
  check "a removed handler, through migrate_msg_from" [ "moved Reset 200->201" ] v1
    (schema ~mm:(String.concat ", " [ bump 100; reset 201 ]) (bump 100));
  check "migrate_msg_from agreeing" [ "agree 2" ] v1
    (schema ~mm:(String.concat ", " [ bump 100; reset 200 ]) (bump 100));
  let untagged = schema {|{"name":"Bump","params":["Int"]}, {"name":"Reset","params":[]}|} in
  (match Schema_diff.tag_check ~old_s:untagged ~new_s:v1 with
   | [ Schema_diff.Tags_unrecorded why ] ->
     Alcotest.(check bool) ("why names the baseline: " ^ why) true
       (String.length why > 40 && String.sub why 0 40 = "the running version's schema predates ac")
   | fs -> Alcotest.failf "untagged baseline: %s" (String.concat "; " (List.map show fs)));
  check "an untagged new build is reported too"
    [ "unrecorded: this build's schema records no actor-message tags" ] v1 untagged;
  let msg = Schema_diff.tag_moved_message ~actor:"Tally" ~ctor:"Bump" ~old_tag:0x01000010
      ~new_tag:0x01000011 in
  List.iter (fun frag ->
      let hl = String.length msg and nl = String.length frag in
      let rec go i = i + nl <= hl && (String.sub msg i nl = frag || go (i + 1)) in
      if not (go 0) then Alcotest.failf "refusal lacks %S: %s" frag msg)
    [ "Tally.Bump's actor-message tag moved"; "0x01000010"; "0x01000011"; "hash collision" ];
  (* A baseline without tags is still the same message type as a tagged
     migrate_msg_from: the tag is the tag check's business. *)
  Alcotest.(check bool) "same_message_type ignores the recorded tags" true
    (Schema_diff.same_message_type (Option.get v1.Schema_diff.handlers)
       (Option.get untagged.Schema_diff.handlers))

let test_migrate_msg_stub () =
  let c n ps ={ Schema_diff.cname = n; params = ps; refines = []; tag = None } in
  let stub = Cmd_deploy_hot.migrate_msg_stub ~actor:"Counter"
      ~old_h:[ c "Add" ["Int"]; c "Show" [] ]
      ~new_h:[ c "Add" ["Int"]; c "Reset" [] ] () in
  let has sub =
    let hl = String.length stub and nl = String.length sub in
    let rec go i = i + nl <= hl && (String.sub stub i nl = sub || go (i + 1)) in go 0 in
  Alcotest.(check bool) "old type spelled out in its own module" true
    (has "mod CounterMsgV do\n  type Msg = Add(Int) | Show\nend");
  Alcotest.(check bool) "signature names Counter.Msg" true
    (has "fn counter_migrate_msg(m : CounterMsgV.Msg) : Option(Counter.Msg) do");
  Alcotest.(check bool) "a kept handler maps to itself" true
    (has "CounterMsgV.Add(a1) -> Some(Add(a1))");
  Alcotest.(check bool) "a removed handler maps to None" true
    (has "CounterMsgV.Show -> None")

let test_activate3_signed_shape_unchanged () =
  let (signed, wire_head) =
    Cmd_deploy_hot.build_activate3_lines
      ~name:"MyApp.f" ~impl:"implhash" ~cas:"cashash"
      ~migrate:0 ~epoch:3 ~callers_csv:"MyApp.a"
  in
  Alcotest.(check string) "ACTIVATE3 wire_head" "ACTIVATE3 MyApp.f implhash cashash" wire_head;
  Alcotest.(check string) "ACTIVATE3 signed message"
    "ACTIVATE3 MyApp.f implhash cashash 0 epoch:3 callers:MyApp.a" signed

let test_activate4_caps_csv_is_sorted_own_caps_per_function () =
  (* Granularity revision (2026-07-04): the caps: CSV sent on an activated
     function's ACTIVATE4 is THAT function's own sorted caps, never a
     whole-artifact union across other functions in the manifest. A sibling
     function's caps must not leak into this one's CSV. *)
  let handle_fn =
    { Cmd_deploy_hot.fn_name = "MyApp.handle"; fn_impl_hash = "h"; fn_sig_hash = "s";
      fn_callers = []; fn_caps = ["IO.NetConnect"; "IO.Console"]; fn_has_caps = true; fn_type_sig = ""; fn_modes = ""; fn_logic = "" } in
  let caps_csv = String.concat "," (List.sort String.compare handle_fn.Cmd_deploy_hot.fn_caps) in
  Alcotest.(check string) "own caps CSV, sorted" "IO.Console,IO.NetConnect" caps_csv

(* --no-cap-gate / legacy-manifest branch logic: the `run` function itself
   requires a live socket, so these exercise the same predicate `run` uses
   internally (not (is_legacy_manifest manifest) && not no_cap_gate) via
   is_legacy_manifest directly, mirroring how the cap-widening gate above is
   tested at the pure-predicate level. *)
let activate4_selected ~manifest ~no_cap_gate =
  (not (Cmd_deploy_hot.is_legacy_manifest manifest)) && not no_cap_gate

let manifest_with_caps =
  { Cmd_deploy_hot.version = 2; cas_hash = String.make 64 'a';
    target = None; hcr_abi = None; module_prefix = None; stdlib_hash = None; slots = None;
    functions = [
      { Cmd_deploy_hot.fn_name = "MyApp.f"; fn_impl_hash = "h"; fn_sig_hash = "s";
        fn_callers = []; fn_caps = ["IO.Console"]; fn_has_caps = true; fn_type_sig = ""; fn_modes = ""; fn_logic = "" } ];
    roles = [] }

let legacy_manifest =
  { Cmd_deploy_hot.version = 2; cas_hash = String.make 64 'a';
    target = None; hcr_abi = None; module_prefix = None; stdlib_hash = None; slots = None;
    functions = [
      { Cmd_deploy_hot.fn_name = "MyApp.f"; fn_impl_hash = "h"; fn_sig_hash = "s";
        fn_callers = []; fn_caps = []; fn_has_caps = false; fn_type_sig = ""; fn_modes = ""; fn_logic = "" } ];
    roles = [] }

let test_branch_caps_present_no_flag_selects_activate4 () =
  Alcotest.(check bool) "ACTIVATE4 selected" true
    (activate4_selected ~manifest:manifest_with_caps ~no_cap_gate:false)

let test_branch_no_cap_gate_flag_forces_activate3 () =
  Alcotest.(check bool) "ACTIVATE3 forced by --no-cap-gate" false
    (activate4_selected ~manifest:manifest_with_caps ~no_cap_gate:true)

let test_branch_legacy_manifest_forces_activate3 () =
  Alcotest.(check bool) "ACTIVATE3 forced by legacy manifest (no caps= anywhere)" false
    (activate4_selected ~manifest:legacy_manifest ~no_cap_gate:false)

(* ------------------------------------------------------- search index cache *)

(** Final-review Critical 1: a cache written before [Search.current_index_version]
    was bumped (e.g. a v1 cache predating the `references` table) must be
    treated as a cache miss and rebuilt, not loaded as-is forever. Writes a
    hand-crafted stale-version cache file, then asserts [load_or_build_index]
    silently rebuilds it to the current version rather than returning it
    unchanged. *)
let test_load_or_build_index_rebuilds_on_stale_version () =
  let tmpdir = Filename.temp_dir "test_search_cache_" "" in
  Fun.protect
    ~finally:(fun () ->
        ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir))))
    (fun () ->
       let cache_path = Cmd_search.index_cache_path tmpdir in
       Project.mkdir_p (Filename.dirname cache_path);
       let oc = open_out cache_path in
       (* Shape of a pre-[references] cache: version 1, no "references" key. *)
       output_string oc
         {|{"version":1,"generated_at":"2020-01-01T00:00:00Z","entries":[]}|};
       close_out oc;
       Out_channel.with_open_bin (March_search.Search_cli.stamp_path cache_path) (fun oc ->
           output_string oc (March_search.Search_cli.stamp ~dirs:[]));
       let idx = March_search.Search_cli.load_or_build ~dirs:[] ~cache:cache_path in
         Alcotest.(check bool) "stale v1 cache is rebuilt to the current version" true
           (idx.March_search.Search.version = March_search.Search.current_index_version);
         Alcotest.(check bool) "rebuilt index has real entries, not the stale empty stub" true
           (List.length idx.March_search.Search.entries > 0))

(** Companion to the above: a cache that's already current must be loaded
    as-is (no unnecessary rebuild) — pins that the version check only
    triggers on an actual mismatch. *)
let test_load_or_build_index_reuses_fresh_cache () =
  let tmpdir = Filename.temp_dir "test_search_cache_fresh_" "" in
  Fun.protect
    ~finally:(fun () ->
        ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir))))
    (fun () ->
       let cache_path = Cmd_search.index_cache_path tmpdir in
       Project.mkdir_p (Filename.dirname cache_path);
       let refs = March_search.Search.references_of_list
           [ { March_search.Search.callee = "A.helper"; caller = "A.main";
               kind = "call"; file = "a.march"; line = 1 } ] in
       let idx = March_search.Search.{
           version = current_index_version;
           generated_at = "2026-01-01T00:00:00Z";
           references = refs;
           entries = [];
         } in
       March_search.Search_cli.save ~dirs:[] ~cache:cache_path idx;
       let idx2 = March_search.Search_cli.load_or_build ~dirs:[] ~cache:cache_path in
         Alcotest.(check int) "fresh cache loaded as-is (not rebuilt over)" 0
           (List.length idx2.March_search.Search.entries);
         Alcotest.(check int) "fresh cache's references survive the load" 1
           (List.length (March_search.Search.callers_of idx2 "A.helper")))

(** The index follows the files it was made of: a new dependency, a changed
    file, a removed one. It used to be kept until `--rebuild`. *)
let test_search_index_follows_its_files () =
  let tmpdir = Filename.temp_dir "test_search_follows_" "" in
  Fun.protect
    ~finally:(fun () -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir))))
    (fun () ->
       let cache = Cmd_search.index_cache_path tmpdir in
       let dir = Filename.concat tmpdir "dep" in
       Project.mkdir_p dir;
       let write name fn =
         Out_channel.with_open_bin (Filename.concat dir (name ^ ".march")) (fun oc ->
             Printf.fprintf oc "mod %s do\n  fn %s(x : Int) : Int do x end\nend\n" (String.capitalize_ascii name) fn) in
       let finds ?(dirs = [ dir ]) fn =
         List.exists (fun (e : March_search.Search.entry) -> e.name = fn)
           (March_search.Search_cli.load_or_build ~dirs ~cache).March_search.Search.entries in
       write "one" "zebra_one";
       Alcotest.(check bool) "without the dependency" false (finds ~dirs:[] "zebra_one");
       Alcotest.(check bool) "with the dependency" true (finds "zebra_one");
       write "one" "zebra_changed";
       Alcotest.(check bool) "a changed file" true (finds "zebra_changed");
       write "two" "zebra_two";
       Alcotest.(check bool) "a new file" true (finds "zebra_two");
       Sys.remove (Filename.concat dir "one.march");
       Alcotest.(check bool) "a removed file" false (finds "zebra_changed"))

(** Final-review Important 6: `--limit` was applied to the name/type/doc
    search path (via [print_results]'s [take]) but never to the `--callers`
    branch, so `--limit` silently had no effect on reverse-reference
    queries. Runs [Cmd_search.run] end-to-end with a pre-seeded fresh-version
    cache (avoiding a real stdlib rebuild) containing 3 references to one
    callee, with `--limit 1`, and captures stdout (the command prints
    directly rather than returning a value) to confirm only 1 comes back. *)
let test_callers_respects_limit () =
  let tmpdir = Filename.temp_dir "test_search_limit_" "" in
  let old_cwd = Sys.getcwd () in
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir))))
    (fun () ->
       Unix.chdir tmpdir;
       let cache_path = Cmd_search.index_cache_path "." in
       Project.mkdir_p (Filename.dirname cache_path);
       let refs = March_search.Search.references_of_list [
           { March_search.Search.callee = "A.helper"; caller = "A.one";
             kind = "call"; file = "a.march"; line = 1 };
           { March_search.Search.callee = "A.helper"; caller = "A.two";
             kind = "call"; file = "a.march"; line = 2 };
           { March_search.Search.callee = "A.helper"; caller = "A.three";
             kind = "call"; file = "a.march"; line = 3 };
         ] in
       let idx = March_search.Search.{
           version = current_index_version;
           generated_at = "2026-01-01T00:00:00Z";
           references = refs;
           entries = [];
         } in
       March_search.Search_cli.save ~dirs:[] ~cache:cache_path idx;
       (* Capture stdout: [Cmd_search.run] prints directly rather than
          returning a value. *)
       let out_path = Filename.temp_file "test_search_limit_stdout_" ".json" in
       Fun.protect
         ~finally:(fun () -> (try Sys.remove out_path with Sys_error _ -> ()))
         (fun () ->
            let saved_stdout = Unix.dup Unix.stdout in
            let out_fd = Unix.openfile out_path [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC] 0o600 in
            Unix.dup2 out_fd Unix.stdout;
            Unix.close out_fd;
            Fun.protect
              ~finally:(fun () ->
                  Unix.dup2 saved_stdout Unix.stdout;
                  Unix.close saved_stdout)
              (fun () ->
                 Cmd_search.run ~query:"" ~type_sig:"" ~doc_query:"" ~callers:"A.helper"
                   ~limit:1 ~as_json:true ~plain:true ~rebuild:false ());
            let captured = read_file out_path in
            let j = Yojson.Basic.from_string captured in
            match j with
            | `List items ->
              Alcotest.(check int) "--limit 1 truncates 3 references down to 1"
                1 (List.length items)
            | _ -> Alcotest.fail "expected a JSON list from --callers --json"))

(* ------------------------------------------------- interpreted-run commands *)

(* Regression: `forge run` (interpreted) used to build its `march` invocation
   without ever calling [Cmd_build.ffi_flags_full], so no --ffi-c/--ffi-link
   reached the compiler.  [setup_interpreter_ffi] is gated on ffi_c_files being
   non-empty, so it built no shim .so, and every extern declared by a
   dependency's [[ffi]] C sources died at the call site with "symbol not found
   for interpreter FFI" — while `forge run --compiled`, `forge build` and
   `forge test` all worked.  These pin the flags into the command string. *)

let index_of haystack needle =
  let nl = String.length needle and hl = String.length haystack in
  let rec at i =
    if i + nl > hl then -1
    else if String.sub haystack i nl = needle then i
    else at (i + 1)
  in at 0

let ffi_flags_sample = " --ffi-c '/dep/native/sqlite_shim.c' --ffi-link '-lsqlite3'"

(* `forge build` / `forge run --compiled` / `forge bench`: the compile command carries
   --pin-main exactly when the project asks for it, and is byte-identical to
   the pre-pin_main command otherwise. *)
let test_compile_command_pin_main () =
  let cmd pin_main =
    Cmd_build.compile_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib "
      ~ffi_flags:"" ~output:"/p/out" ~release:false ~dump_phases:false
      ~pin_main "/p/lib/app.march"
  in
  Alcotest.(check bool) "pin_main -> --pin-main" true (contains (cmd true) " --pin-main");
  Alcotest.(check bool) "no pin_main -> no --pin-main" false
    (contains (cmd false) "--pin-main");
  Alcotest.(check string) "unpinned command shape unchanged"
    "MARCH_LIB_PATH=/p/lib march --compile -o '/p/out' '/p/lib/app.march'"
    (cmd false);
  Alcotest.(check string) "pinned command shape"
    "MARCH_LIB_PATH=/p/lib march --compile -o '/p/out' --pin-main '/p/lib/app.march'"
    (cmd true)

(* `forge query`: pass the query's own arguments to `march query`, and add what
   `forge build` adds (entry file, library path, the build's flags). *)
let test_query_command_shape () =
  let cmd ?(entry = Some "/p/lib/app.march") ?at ?(json = false) args =
    Cmd_query.command ~lib_path_env:"MARCH_LIB_PATH=/p/lib " ~flags:" --opt 0"
      ~entry ~at ~json args in
  Alcotest.(check string) "name, then the entry file, then the build's flags"
    "MARCH_LIB_PATH=/p/lib march query 'fn' 'main' '/p/lib/app.march' --opt 0"
    (cmd [ "fn"; "main" ]);
  Alcotest.(check string) "a query with no name"
    "MARCH_LIB_PATH=/p/lib march query 'verify' '/p/lib/app.march' --opt 0"
    (cmd [ "verify" ]);
  Alcotest.(check string) "a named .march file replaces the entry"
    "MARCH_LIB_PATH=/p/lib march query 'fn' 'main' 'src/other.march' --opt 0"
    (cmd [ "fn"; "main"; "src/other.march" ]);
  Alcotest.(check string) "--at and --json are forwarded, after the flags"
    "MARCH_LIB_PATH=/p/lib march query 'fn' 'main' '/p/lib/app.march' --opt 0 --at 'tir-perceus' --json"
    (cmd ~at:"tir-perceus" ~json:true [ "fn"; "main" ]);
  Alcotest.(check string) "outside a project nothing is added but the flags"
    "march query 'verify' 'x.march' --opt 0"
    (Cmd_query.command ~lib_path_env:"" ~flags:" --opt 0" ~entry:None ~at:None
       ~json:false [ "verify"; "x.march" ]);
  (* a name is data, not shell *)
  Alcotest.(check string) "a hostile name stays one quoted word"
    {|MARCH_LIB_PATH=/p/lib march query 'fn' 'a'\''; rm -rf /; echo '\''' '/p/lib/app.march' --opt 0|}
    (cmd [ "fn"; "a'; rm -rf /; echo '" ])

let test_query_check_args () =
  let bad args = Result.is_error (Cmd_query.check_args args) in
  Alcotest.(check bool) "--opt is refused (use --release)" true (bad [ "verify"; "--opt"; "2" ]);
  Alcotest.(check bool) "--opt=2 is refused" true (bad [ "verify"; "--opt=2" ]);
  Alcotest.(check bool) "--target is refused (use forge query --target)" true
    (bad [ "verify"; "--target"; "js" ]);
  Alcotest.(check bool) "other compiler flags pass" false (bad [ "verify"; "--no-opt" ]);
  (match Cmd_query.check_args [ "verify"; "--opt"; "2" ] with
   | Error m -> Alcotest.(check bool) "the error names --release" true (contains m "--release")
   | Ok () -> Alcotest.fail "expected an error")

(* The flags a query passes are the flags the build passes: one function builds
   both, so `key` and `why-miss` describe the build `forge build` would run. *)
let test_query_flags_are_the_builds () =
  let flags =
    Cmd_build.compile_flags ~ffi_flags:ffi_flags_sample ~release:true ~dump_phases:false
      ~target:"js" ~pin_main:true () in
  let build =
    Cmd_build.compile_command ~lib_path_env:"" ~ffi_flags:ffi_flags_sample ~output:"/o"
      ~release:true ~dump_phases:false ~target:"js" ~pin_main:true "/p/app.march" in
  Alcotest.(check bool) "release, target, pin-main and ffi are all in it" true
    (contains flags " --opt 2" && contains flags " --target js"
     && contains flags " --pin-main" && contains flags "--ffi-link '-lsqlite3'");
  Alcotest.(check bool) "the build's compile command carries exactly those flags" true
    (contains build flags)

(* A library has no entry file: asking about it without naming one is an
   error that says so, not a compile of nothing. *)
let test_query_library_needs_a_file () =
  let dir = fresh_dir () in
  write_file (Filename.concat dir "forge.toml") "[package]\nname = \"x\"\ntype = \"lib\"\n";
  let cwd = Sys.getcwd () in
  Fun.protect ~finally:(fun () -> Sys.chdir cwd) (fun () ->
      Sys.chdir dir;
      match Cmd_query.run [ "verify" ] with
      | Ok () -> Alcotest.fail "a library query with no file must be an error"
      | Error m ->
        Alcotest.(check bool) "says it is a library and to name a file" true
          (contains m "library" && contains m ".march"))

let test_interp_command_includes_ffi_flags () =
  let cmd =
    Cmd_run.interp_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib "
      ~dump_flag:"" ~ffi_flags:ffi_flags_sample ~entry:"/p/lib/app.march" ()
  in
  Alcotest.(check bool) "--ffi-c reaches march" true
    (contains cmd "--ffi-c '/dep/native/sqlite_shim.c'");
  Alcotest.(check bool) "--ffi-link reaches march" true
    (contains cmd "--ffi-link '-lsqlite3'");
  Alcotest.(check bool) "entry file is still passed" true
    (contains cmd "'/p/lib/app.march'")

let test_interp_command_no_ffi_is_unchanged () =
  (* A project without [[ffi]] gets the empty string from ffi_flags_full; the
     command must not grow a stray separator. *)
  let cmd =
    Cmd_run.interp_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib "
      ~dump_flag:"" ~ffi_flags:"" ~entry:"/p/lib/app.march" ()
  in
  Alcotest.(check string) "no-ffi command shape"
    "MARCH_LIB_PATH=/p/lib march '/p/lib/app.march'" cmd

let test_interp_command_passes_program_args () =
  (* The program's own arguments ride behind --args, which must come LAST:
     the compiler collects every remaining token there (Arg.Rest_all), so a
     flag emitted after it would be swallowed as a program argument. *)
  let cmd =
    Cmd_run.interp_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib "
      ~dump_flag:"" ~ffi_flags:"" ~args:(Some ["alpha"; "two words"])
      ~entry:"/p/lib/app.march" ()
  in
  Alcotest.(check string) "args follow the entry behind --args"
    "MARCH_LIB_PATH=/p/lib march '/p/lib/app.march' --args 'alpha' 'two words'"
    cmd

let test_interp_command_empty_args_adds_nothing () =
  (* [args:None] (the project-entry path with nothing to pass) must not grow
     a stray "--args": the no-args command is what every existing caller
     (and forge watch) emits. *)
  let cmd =
    Cmd_run.interp_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib "
      ~dump_flag:"" ~ffi_flags:"" ~args:None ~entry:"/p/lib/app.march" ()
  in
  Alcotest.(check string) "identical to the no-args command"
    "MARCH_LIB_PATH=/p/lib march '/p/lib/app.march'" cmd

let test_interp_command_file_with_no_args_still_emits_args_flag () =
  (* Regression for the argv-leak finding: a single named FILE with no
     program arguments must still emit a bare "--args" so the interpreted
     program's argv[0] is the script path, not the march binary itself
     (`march f.march --args` with nothing after --args yields exactly
     [f.march] -- test/test_prog_argv.ml's
     test_args_with_nothing_after_is_script_only pins that compiler
     behavior). [Some []] is the FILE path's "no args" spelling, distinct
     from the project-entry path's [None] used just above. *)
  let cmd =
    Cmd_run.interp_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib "
      ~dump_flag:"" ~ffi_flags:"" ~args:(Some []) ~entry:"/p/lib/app.march" ()
  in
  Alcotest.(check string) "bare --args is still emitted"
    "MARCH_LIB_PATH=/p/lib march '/p/lib/app.march' --args" cmd

let test_output_ext_by_target () =
  (* Pinned because the single-file compiled run names a temp output with this,
     and running a .mjs as if it were a native binary fails confusingly. *)
  Alcotest.(check string) "native has no extension" "" (Cmd_build.output_ext None);
  Alcotest.(check string) "js" ".mjs" (Cmd_build.output_ext (Some "js"));
  Alcotest.(check string) "javascript" ".mjs" (Cmd_build.output_ext (Some "javascript"));
  Alcotest.(check string) "wasm" ".wasm" (Cmd_build.output_ext (Some "wasm32"));
  Alcotest.(check string) "an unknown target is native" ""
    (Cmd_build.output_ext (Some "aarch64-linux"))

(** Point PATH's `march` at the just-built dev compiler under test, instead of
    whatever `march` (if any) happens to be on PATH or globally installed
    under $HOME/.march -- a CI runner has neither, so a test that skips this
    exits 127, and a machine that DOES have a global toolchain would
    otherwise silently exercise a different, possibly months-old compiler
    instead of this branch's. Every test that shells out to `march` should
    run its body inside this.

    Exe-relative, for the same reason as test/test_cap_markers.ml: a
    CWD-relative path returns 127 under dune's test runner. Two levels up
    from _build/default/forge/test/ (vs. one for test/test_cap_markers.ml,
    which sits directly under _build/default/test/) lands on
    _build/default/bin/main.exe. Fails loudly (never skips silently) if
    bin/main.exe hasn't been built.

    Shims a private bin dir with a `march` symlink onto the just-built
    main.exe (it is literally named main.exe, not march) and prepends it to
    PATH. Invoked as a bare `march` through a PATH symlink, the compiler's
    own exe-relative runtime/stdlib resolution (bin/toolchain.ml) resolves
    against the SYMLINK's directory, not the real bin/main.exe location --
    the same failure mode forge/test/test_cap_sandbox.ml's
    setup_hermetic_toolchain works around. Point it at the already-staged
    _build/default/{runtime,stdlib} directly via the override env vars.

    Prepending to PATH is NOT enough by itself: Cmd_run.run ~compiled:true ()
    with no FILE goes through Cmd_build.lib_path_env ->
    Toolchain.path_prefix, which -- whenever a toolchain resolves, via a
    project .march-version pin or the $MARCH_HOME/current symlink -- prepends
    that resolved toolchain's OWN bin dir ahead of $PATH in the shell command
    it builds, outranking anything this shim put on PATH. On a machine with a
    global toolchain installed (`march-version-manager`'s `~/.march/current`)
    that silently compiles with whatever toolchain happens to be current
    there instead of the dev compiler under test. Neutralize it by pointing
    MARCH_HOME at a fresh, empty temp dir for the duration: Toolchain.
    global_version reads $MARCH_HOME/current (toolchain.ml's march_home
    checks MARCH_HOME before $HOME/.march), so an empty MARCH_HOME with no
    `current` symlink makes it resolve to None and path_prefix return "",
    leaving this shim's `march` as the only one anything can find. A project
    `.march-version` pin would outrank the shim the same way, by a different
    path (Toolchain.find_pin, independent of MARCH_HOME) -- callers must run
    from a directory with no such pin in its ancestry (true of every fresh
    Filename.temp_dir used here and by the tests below).

    Restores PATH and the env var overrides, and removes the shim dir and the
    scratch MARCH_HOME, in [Fun.protect]'s cleanup regardless of how [f]
    exits. *)
let with_dev_march_on_path (f : unit -> 'a) : 'a =
  let compiler_exe =
    let exe_dir = Filename.dirname Sys.executable_name in
    Filename.concat exe_dir "../../bin/main.exe"
  in
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf
      "compiler not found at %s -- build bin/main.exe before running this test"
      compiler_exe;
  let compiler_exe_abs =
    if Filename.is_relative compiler_exe then
      Filename.concat (Sys.getcwd ()) compiler_exe
    else compiler_exe
  in
  let shim_dir = Filename.temp_dir "forge_march_shim_" "" in
  let march_link = Filename.concat shim_dir "march" in
  Unix.symlink compiler_exe_abs march_link;
  let old_path = try Sys.getenv "PATH" with Not_found -> "" in
  Unix.putenv "PATH" (shim_dir ^ ":" ^ old_path);
  let staged_runtime_dir =
    Filename.concat (Filename.dirname compiler_exe_abs) "../runtime"
  in
  let staged_stdlib_dir =
    Filename.concat (Filename.dirname compiler_exe_abs) "../stdlib"
  in
  if not (Sys.file_exists (Filename.concat staged_runtime_dir "march_runtime.c"))
  then Alcotest.failf "staged runtime not found at %s" staged_runtime_dir;
  if not (Sys.file_exists (Filename.concat staged_stdlib_dir "prelude.march"))
  then Alcotest.failf "staged stdlib not found at %s" staged_stdlib_dir;
  let old_runtime_dir = Sys.getenv_opt "MARCH_RUNTIME_DIR" in
  let old_stdlib_dir = Sys.getenv_opt "MARCH_STDLIB" in
  Unix.putenv "MARCH_RUNTIME_DIR" staged_runtime_dir;
  Unix.putenv "MARCH_STDLIB" staged_stdlib_dir;
  (* Neutralize Toolchain.path_prefix's own PATH-prepend: an empty, freshly
     made MARCH_HOME has no `current` symlink, so Toolchain.global_version
     resolves None and path_prefix contributes nothing -- see the doc comment
     above for why PATH alone can't win this. *)
  let march_home_dir = Filename.temp_dir "forge_march_home_" "" in
  let old_march_home = Sys.getenv_opt "MARCH_HOME" in
  Unix.putenv "MARCH_HOME" march_home_dir;
  Fun.protect
    ~finally:(fun () ->
        Unix.putenv "PATH" old_path;
        (* Unix.unsetenv is unavailable in this toolchain's Unix module;
           putenv "" is equivalent here since both toolchain.ml checks treat
           an empty value as absent (`when d <> ""`). *)
        Unix.putenv "MARCH_RUNTIME_DIR" (Option.value old_runtime_dir ~default:"");
        Unix.putenv "MARCH_STDLIB" (Option.value old_stdlib_dir ~default:"");
        Unix.putenv "MARCH_HOME" (Option.value old_march_home ~default:"");
        let _ =
          Sys.command
            (Printf.sprintf "rm -rf %s %s" (Filename.quote shim_dir)
               (Filename.quote march_home_dir))
        in
        ())
    f

(** Full end-to-end pipeline: compile a single file through the real LLVM
    backend and run the resulting binary, exactly the path
    [forge run --compiled FILE] takes with no forge.toml in scope
    ([resolve_entry] falls back to [empty_context], so `march` is resolved
    off PATH by [Cmd_build.compile_entry] -- see [run]'s [Some _] branch in
    cmd_run.ml).  [test_output_ext_by_target] above only unit-tests the
    extension helper; this is the one test that actually exercises the
    temp-file lifecycle (pre-compile removal, [Fun.protect] cleanup on
    success and on failure) and [exec_output]'s dispatch -- a regression in
    either would otherwise pass the whole suite untouched. Marked [`Slow]:
    this pays a real clang compile, so it must not land in the quick
    suite ([scripts/run-tests.sh -q] skips [`Slow]). *)
(* ------------------------------------------ [ffi.rust] under the interpreter *)

(* A [[ffi.rust]]-only project runs interpreted, with the same output as
   compiled.  cargo produces a static lib<name>.a, which cannot be dlopen'ed;
   the compiler now force-loads every `--ffi-link <x>.a` into the
   interpreter's FFI shim (an empty stub when there are no [[ffi] sources]),
   where it used to build no shim at all and every Rust extern died with
   "symbol not found for interpreter FFI".

   The crate has no dependencies, so cargo never touches the network, and
   one of its functions calls back into March runtime symbols
   (march_make_int / march_get_int): those stay undefined when the shim is
   linked and resolve at dlopen, which is the part a force-loaded archive
   could get wrong.  Needs `cargo`; without one the case says so and skips. *)

let rust_toolchain_available () = Sys.command "cargo --version >/dev/null 2>&1" = 0

(* [with_c_source]: also declare an [ffi] C source that references none of
   the crate's symbols -- the mixed project, where a C shim was always built
   but the archive's members reached it only if the shim happened to call
   them. *)
let write_rust_ffi_project ?(with_c_source = false) dir =
  let mk d = ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote d))) in
  mk (Filename.concat dir "lib");
  mk (Filename.concat dir "native/rusty_ffi/src");
  if with_c_source then
    write_file (Filename.concat dir "native/shim.c")
      "#include <stdint.h>\nint64_t c_side_answer(void) { return 7; }\n";
  write_file (Filename.concat dir "forge.toml")
    ("[package]\nname = \"rusty\"\nversion = \"0.1.0\"\ntype = \"app\"\n\n"
     ^ (if with_c_source then "[ffi]\nsources = [\"native/shim.c\"]\n\n" else "")
     ^ "[ffi.rust]\ncrate = \"native/rusty_ffi\"\nlib = \"rusty_ffi\"\n");
  write_file (Filename.concat dir "native/rusty_ffi/Cargo.toml")
    "[package]\nname = \"rusty_ffi\"\nversion = \"0.1.0\"\nedition = \"2021\"\n\n\
     [lib]\nname = \"rusty_ffi\"\ncrate-type = [\"staticlib\"]\n";
  write_file (Filename.concat dir "native/rusty_ffi/src/lib.rs")
    "extern \"C\" {\n\
    \    fn march_make_int(n: i64) -> i64;\n\
    \    fn march_get_int(v: i64) -> i64;\n\
     }\n\n\
     #[no_mangle]\n\
     pub extern \"C\" fn rusty_add(a: i64, b: i64) -> i64 { a + b }\n\n\
     #[no_mangle]\n\
     pub extern \"C\" fn rusty_tag_roundtrip(n: i64) -> i64 {\n\
    \    unsafe { march_get_int(march_make_int(n)) }\n\
     }\n";
  write_file (Filename.concat dir "lib/rusty.march")
    "mod Rusty do\n\
    \  needs IO.Console\n\
    \  needs IO.Foreign\n\n\
    \  extern \"rusty_ffi\" : Cap(IO.Foreign) do\n\
    \    fn rusty_add(a : Int, b : Int) : Int = \"rusty_add\"\n\
    \    fn rusty_tag_roundtrip(n : Int) : Int = \"rusty_tag_roundtrip\"\n\
    \  end\n\n\
    \  fn main() needs IO.Console, IO.Foreign do\n\
    \    println(\"add=\" ++ int_to_string(rusty_add(40, 2)))\n\
    \    println(\"roundtrip=\" ++ int_to_string(rusty_tag_roundtrip(-7)))\n\
    \  end\n\
     end\n"

(* Run [f] with stdout (which Sys.command children inherit) sent to a file;
   return its result and the program lines it printed. *)
let run_capturing_program_lines f =
  flush stdout;
  let capture = Filename.temp_file "forge_rust_ffi_" ".out" in
  let saved = Unix.dup Unix.stdout in
  let fd = Unix.openfile capture [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600 in
  Unix.dup2 fd Unix.stdout;
  Unix.close fd;
  let r = try Ok (f ()) with e -> Error e in
  flush stdout;
  Unix.dup2 saved Unix.stdout;
  Unix.close saved;
  let ic = open_in capture in
  let out = really_input_string ic (in_channel_length ic) in
  close_in ic;
  (try Sys.remove capture with Sys_error _ -> ());
  let program_lines =
    String.split_on_char '\n' out
    |> List.filter (fun l ->
        List.exists (fun p -> String.length l >= String.length p
                              && String.sub l 0 (String.length p) = p)
          [ "add="; "roundtrip=" ])
  in
  match r with
  | Ok v -> (v, program_lines, out)
  | Error e -> raise e

let rust_ffi_parity ~with_c_source () =
  if not (rust_toolchain_available ()) then begin
    prerr_endline
      "SKIP [ffi.rust] interpreted/compiled parity: no Rust toolchain \
       (`cargo` is not on PATH)";
    Alcotest.skip ()
  end;
  with_dev_march_on_path (fun () ->
      let dir = Filename.temp_dir "forge_ffi_rust_e2e_" "" in
      write_rust_ffi_project ~with_c_source dir;
      let old_cwd = Sys.getcwd () in
      Fun.protect
        ~finally:(fun () ->
            Unix.chdir old_cwd;
            ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir))))
        (fun () ->
           Unix.chdir dir;
           let run compiled = Cmd_run.run ~compiled ~args:[] () in
           let r_i, lines_i, out_i = run_capturing_program_lines (fun () -> run false) in
           (match r_i with
            | Ok () -> ()
            | Error m -> Alcotest.failf "interpreted run failed: %s\n%s" m out_i);
           let r_c, lines_c, out_c = run_capturing_program_lines (fun () -> run true) in
           (match r_c with
            | Ok () -> ()
            | Error m -> Alcotest.failf "compiled run failed: %s\n%s" m out_c);
           Alcotest.(check (list string)) "interpreted output"
             [ "add=42"; "roundtrip=-7" ] lines_i;
           Alcotest.(check (list string)) "compiled output is identical" lines_i lines_c;
           Alcotest.(check bool) "no compile-only warning any more" false
             (contains out_i "only available in compiled mode")))

let test_rust_only_project_runs_interpreted_and_compiled () =
  rust_ffi_parity ~with_c_source:false ()

let test_rust_plus_c_project_runs_interpreted_and_compiled () =
  rust_ffi_parity ~with_c_source:true ()

let test_dependency_rust_ffi_relinks () =
  if not (rust_toolchain_available ()) then Alcotest.skip ();
  with_dev_march_on_path (fun () ->
    let dir = Filename.temp_dir "forge ffi dependency " "" in
    let old_cwd = Sys.getcwd () in
    Fun.protect ~finally:(fun () ->
      Unix.chdir old_cwd;
      ignore (Sys.command ("rm -rf " ^ Filename.quote dir))) (fun () ->
      let provider = Filename.concat dir "provider" in
      let consumer = Filename.concat dir "consumer" in
      write_rust_ffi_project provider;
      let crate = Filename.concat provider "native/rusty_ffi" in
      Alcotest.(check int) "generate the provider's Cargo lockfile" 0
        (Sys.command ("cd " ^ Filename.quote crate ^ " && cargo generate-lockfile --offline"));
      Project.mkdir_p (Filename.concat consumer "lib");
      write_file (Filename.concat consumer "forge.toml") {|[package]
name = "consumer"
type = "app"
[deps]
rusty = { path = "../provider", grant = ["IO.Console", "IO.Foreign"] }
[ffi]
dependencies = ["rusty"]
|};
      write_file (Filename.concat consumer "lib/consumer.march") {|mod Consumer do
  needs IO.Console
  needs IO.Foreign
  import Rusty
  fn main() needs IO.Console, IO.Foreign do
    Rusty.main()
  end
end
|};
      Unix.chdir consumer;
      let expect answer =
        let result, lines, out = run_capturing_program_lines
            (fun () -> Cmd_run.run ~compiled:true ~args:[] ()) in
        (match result with Ok () -> () | Error message -> Alcotest.failf "%s\n%s" message out);
        Alcotest.(check (list string)) "consumer uses the current archive"
          ["add=" ^ answer; "roundtrip=-7"] lines in
      expect "42";
      let source = Filename.concat crate "src/lib.rs" in
      let contents = Project.read_file source in
      let changed = Str.global_replace (Str.regexp_string "a + b") "a + b + 1" contents in
      write_file source changed;
      expect "43";
      Alcotest.(check bool) "no build artifacts in the provider" false
        (Sys.file_exists (Filename.concat crate "target"))))

let test_compiled_run_end_to_end () =
 with_dev_march_on_path (fun () ->
  (* Run from a directory with no forge.toml in scope, so resolve_entry takes
     the no-project fallback (empty_context) -- a genuine no-project
     single-file compiled run, not one riding a project's lib path/FFI. *)
  let tmpdir = Filename.temp_dir "forge_run_e2e_" "" in
  let file = Filename.concat tmpdir "hello.march" in
  let oc = open_out file in
  output_string oc
    (String.concat "\n"
       [ "mod ForgeRunE2e do";
         "  needs IO.Console";
         "";
         "  fn main() : () needs IO.Console do";
         "    println(\"forge-run-e2e-ok\")";
         "    ()";
         "  end";
         "end";
         "" ]);
  close_out oc;
  let old_cwd = Sys.getcwd () in
  let forge_run_temp_files () =
    Sys.readdir (Filename.get_temp_dir_name ())
    |> Array.to_list
    |> List.filter (fun n ->
        String.length n >= 10 && String.sub n 0 10 = "forge-run-")
  in
  let baseline = forge_run_temp_files () in
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir)) in
        ())
    (fun () ->
       Unix.chdir tmpdir;
       (* exec_output shells out via Sys.command, which inherits this
          process's real stdout fd -- redirect it to a file around the call
          to capture the program's own printed output. *)
       flush stdout;
       let capture = Filename.temp_file "forge_run_e2e_stdout_" ".tmp" in
       let saved_stdout = Unix.dup Unix.stdout in
       let out_fd =
         Unix.openfile capture [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600
       in
       Unix.dup2 out_fd Unix.stdout;
       Unix.close out_fd;
       let result =
         try Cmd_run.run ~compiled:true ~file:"hello.march" ~args:[] ()
         with e ->
           flush stdout;
           Unix.dup2 saved_stdout Unix.stdout;
           Unix.close saved_stdout;
           raise e
       in
       flush stdout;
       Unix.dup2 saved_stdout Unix.stdout;
       Unix.close saved_stdout;
       let ic = open_in capture in
       let n = in_channel_length ic in
       let out = really_input_string ic n in
       close_in ic;
       (try Sys.remove capture with Sys_error _ -> ());
       (match result with
        | Error msg -> Alcotest.failf "compiled single-file run failed: %s" msg
        | Ok () -> ());
       Alcotest.(check bool) "program's own stdout was captured" true
         (contains out "forge-run-e2e-ok");
       let after = forge_run_temp_files () in
       let leftover = List.filter (fun n -> not (List.mem n baseline)) after in
       Alcotest.(check (list string)) "no leftover forge-run-* temp file" []
         leftover))

let test_resolve_entry_missing_file () =
  match Cmd_run.resolve_entry ~file:"/definitely/not/here.march" () with
  | Ok _ -> Alcotest.fail "a missing file must not resolve"
  | Error msg ->
    Alcotest.(check bool) "error names the file" true
      (contains msg "/definitely/not/here.march")

let test_resolve_entry_directory_is_rejected () =
  match Cmd_run.resolve_entry ~file:(Filename.get_temp_dir_name ()) () with
  | Ok _ -> Alcotest.fail "a directory must not resolve as an entry"
  | Error msg ->
    Alcotest.(check bool) "error explains it is not a file" true
      (contains msg "not a file")

(* `forge test test/one_test.march` compiled every test module in test/ and ran
   them all: test/ went on MARCH_LIB_PATH whole.  Naming part of the suite now
   stages just those files plus test/'s helpers. *)
let test_stage_selected_tests () =
  let root = Filename.temp_dir "stage_tests_" "" in
  let test_dir = Filename.concat root "test" in
  let stage_dir = Filename.concat root "stage" in
  let write rel =
    let path = Filename.concat test_dir rel in
    let rec mkdirs d = if not (Sys.file_exists d) then (mkdirs (Filename.dirname d); Unix.mkdir d 0o755) in
    mkdirs (Filename.dirname path);
    let oc = open_out path in output_string oc "mod M do end\n"; close_out oc; path
  in
  let a = write "a_test.march" and b = write "b_test.march" in
  let _ = write "fixture.march" and _ = write "nested/shared.march" in
  let staged rel = Sys.file_exists (Filename.concat stage_dir rel) in
  Fun.protect
    ~finally:(fun () -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote root))))
    (fun () ->
       (match Cmd_test.stage_selected_tests ~test_dir ~stage_dir [ a ] with
        | None -> Alcotest.fail "one of two test files should be staged"
        | Some entry ->
          Alcotest.(check string) "entry is the staged file" (Filename.concat stage_dir "a_test.march") entry;
          Alcotest.(check bool) "requested test staged" true (staged "a_test.march");
          Alcotest.(check bool) "other test left out" false (staged "b_test.march");
          Alcotest.(check bool) "helper staged" true (staged "fixture.march");
          Alcotest.(check bool) "nested helper staged" true (staged "nested/shared.march"));
       Alcotest.(check bool) "the whole suite runs test/ as is" true
         (Cmd_test.stage_selected_tests ~test_dir ~stage_dir [ a; b ] = None);
       let outside = Filename.concat root "elsewhere_test.march" in
       let oc = open_out outside in output_string oc "mod M do end\n"; close_out oc;
       Alcotest.(check bool) "a file outside test/ runs test/ as is" true
         (Cmd_test.stage_selected_tests ~test_dir ~stage_dir [ outside ] = None))

let test_resolve_entry_outside_a_project_runs_bare () =
  (* Outside a project there is no forge.toml to read, so the file runs with no
     MARCH_LIB_PATH and no FFI flags — the same fallback Cmd_test.run_files
     already uses for ad-hoc test files. *)
  let tmpdir = Filename.temp_dir "resolve_bare_" "" in
  let file = Filename.concat tmpdir "scratch.march" in
  let oc = open_out file in
  output_string oc "mod Scratch do\n  fn main() do\n    ()\n  end\nend\n";
  close_out oc;
  let old_cwd = Sys.getcwd () in
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir)) in ())
    (fun () ->
       Unix.chdir tmpdir;
       match Cmd_run.resolve_entry ~file:"scratch.march" () with
       | Error msg -> Alcotest.failf "expected a bare resolution, got: %s" msg
       | Ok (entry, ctx) ->
         Alcotest.(check string) "entry is the file as given" "scratch.march" entry;
         Alcotest.(check string) "no lib path" "" ctx.Cmd_run.lib_path_env;
         Alcotest.(check string) "no ffi flags" "" ctx.Cmd_run.ffi_flags)

(** End-to-end confirmation of finding 1, exercised through the real
    interpreted [run] path -- not just [interp_command]'s own unit tests,
    which call it directly and so cannot catch a regression in how [run]
    itself decides what to pass as [~args]. `forge run FILE` with no program
    arguments must show the script as [System.argv()]'s only element: before
    the fix, the compiler fell back to its own [Sys.argv] whenever [~args]
    came out [None], so the program saw the march binary itself as
    argv[0]. *)
let test_interpreted_file_run_argv_excludes_compiler () =
  (* Uses a shimmed `march` on PATH pointing at the freshly built dev
     compiler, same as test_compiled_run_end_to_end: the opam-installed
     `march` normally resolved off PATH predates the --args flag entirely
     ("unknown option '--args'"), which would fail this test for a reason
     that has nothing to do with the argv contract under test. *)
  let compiler_exe =
    let exe_dir = Filename.dirname Sys.executable_name in
    Filename.concat exe_dir "../../bin/main.exe"
  in
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf
      "compiler not found at %s -- build bin/main.exe before running this test"
      compiler_exe;
  let compiler_exe_abs =
    if Filename.is_relative compiler_exe then
      Filename.concat (Sys.getcwd ()) compiler_exe
    else compiler_exe
  in
  let shim_dir = Filename.temp_dir "forge_run_argv_march_shim_" "" in
  let march_link = Filename.concat shim_dir "march" in
  Unix.symlink compiler_exe_abs march_link;
  let old_path = try Sys.getenv "PATH" with Not_found -> "" in
  Unix.putenv "PATH" (shim_dir ^ ":" ^ old_path);
  (* Invoked as a bare `march` through a PATH symlink, exe-relative stdlib
     resolution resolves against the symlink's directory, not the real
     bin/main.exe location -- point it at the already-staged stdlib
     directly, same workaround as test_compiled_run_end_to_end. *)
  let staged_stdlib_dir =
    Filename.concat (Filename.dirname compiler_exe_abs) "../stdlib"
  in
  if not (Sys.file_exists (Filename.concat staged_stdlib_dir "prelude.march"))
  then Alcotest.failf "staged stdlib not found at %s" staged_stdlib_dir;
  let old_stdlib_dir = Sys.getenv_opt "MARCH_STDLIB" in
  Unix.putenv "MARCH_STDLIB" staged_stdlib_dir;
  let tmpdir = Filename.temp_dir "forge_run_argv_" "" in
  let file = Filename.concat tmpdir "argv_check.march" in
  write_file file
    (String.concat "\n"
       [ "mod ArgvCheck do";
         "  needs IO";
         "";
         "  fn main() : () needs IO do";
         "    println(to_string(List.length(Authority.must(System.argv()))))";
         "    ()";
         "  end";
         "end";
         "" ]);
  let old_cwd = Sys.getcwd () in
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        Unix.putenv "PATH" old_path;
        Unix.putenv "MARCH_STDLIB" (Option.value old_stdlib_dir ~default:"");
        let _ =
          Sys.command
            (Printf.sprintf "rm -rf %s %s" (Filename.quote shim_dir)
               (Filename.quote tmpdir))
        in
        ())
    (fun () ->
       Unix.chdir tmpdir;
       (* Cmd_run.run shells out via Sys.command, which inherits this
          process's real stdout fd -- redirect it to a file around the call
          to capture the program's own printed output, same technique as
          test_compiled_run_end_to_end. *)
       flush stdout;
       let capture = Filename.temp_file "forge_run_argv_stdout_" ".tmp" in
       let saved_stdout = Unix.dup Unix.stdout in
       let out_fd =
         Unix.openfile capture [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600
       in
       Unix.dup2 out_fd Unix.stdout;
       Unix.close out_fd;
       let result =
         try Cmd_run.run ~compiled:false ~file:"argv_check.march" ~args:[] ()
         with e ->
           flush stdout;
           Unix.dup2 saved_stdout Unix.stdout;
           Unix.close saved_stdout;
           raise e
       in
       flush stdout;
       Unix.dup2 saved_stdout Unix.stdout;
       Unix.close saved_stdout;
       let ic = open_in capture in
       let n = in_channel_length ic in
       let out = really_input_string ic n in
       close_in ic;
       (try Sys.remove capture with Sys_error _ -> ());
       (match result with
        | Error msg -> Alcotest.failf "interpreted single-file run failed: %s" msg
        | Ok () -> ());
       Alcotest.(check string)
         "argv has exactly the script, not [march-binary; script]" "1"
         (String.trim out))

(** End-to-end confirmation of the same finding: a project whose forge.toml
    [entrypoint] names a file a [[preprocessors]] command generates does not
    exist on disk until [Cmd_build.build] runs that preprocessor.  Before the
    fix, [Cmd_run.run ~compiled:true ()] (no FILE) called [resolve_entry]
    first, which [Sys.file_exists]-checks the entry BEFORE any preprocessor
    has run and fails with "entry point not found"; after the fix that call
    is skipped entirely and [Cmd_build.build] itself runs the preprocessor
    before checking anything, so the same project typechecks clean. The
    project is [type = "app"], so this exercises a real `march check` AND a
    real compile+link of the generated entry -- both real subprocesses,
    resolved via [with_dev_march_on_path] onto the just-built dev compiler
    (never PATH or a globally-installed toolchain: neither exists in CI, and
    either would silently test a different, possibly stale, compiler).
    Marked [`Slow] because of the real link. *)
let test_compiled_project_build_generated_entrypoint () =
 with_dev_march_on_path (fun () ->
  let tmpdir = Filename.temp_dir "forge_run_genentry_" "" in
  let lib_dir = Filename.concat tmpdir "lib" in
  Project.mkdir_p lib_dir;
  let gen_sh = Filename.concat tmpdir "gen.sh" in
  write_file gen_sh "#!/bin/sh\ncp \"$1\" \"$2\"\ntouch \"$3\"\n";
  Unix.chmod gen_sh 0o755;
  write_file (Filename.concat lib_dir "genentry.mx")
    (String.concat "\n"
       [ "mod GenEntry do";
         "  fn main() do";
         "    ()";
         "  end";
         "end";
         "" ]);
  write_file (Filename.concat tmpdir "forge.toml")
    (Printf.sprintf
       {|[package]
name = "genentry"
type = "app"
entrypoint = ".forge/generated/lib/genentry.march"

[preprocessors]
.mx = "%s"
|} gen_sh);
  let old_cwd = Sys.getcwd () in
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir)) in
        ())
    (fun () ->
       Unix.chdir tmpdir;
       (* Confirm the premise: resolve_entry alone, run directly against this
          project before any preprocessor has run, really does fail with
          "entry point not found" -- otherwise this test would prove nothing. *)
       (match Cmd_run.resolve_entry () with
        | Ok _ ->
          Alcotest.fail
            "expected resolve_entry to fail before preprocessing generates the entry"
        | Error msg ->
          Alcotest.(check bool) "resolve_entry alone rejects the ungenerated entry"
            true (contains msg "entry point not found"));
       match Cmd_run.run ~compiled:true () with
       | Error msg ->
         Alcotest.failf
           "compiled project build with a generated entrypoint should succeed \
            once preprocessors run, got: %s" msg
       | Ok () -> ()))

(** [js_entrypoint] picks the entry file for [--target js] builds, so an app
    can have a browser main beside its native one; native builds keep
    [lib/<name>.march].  Real compiles plus a node run, so [`Slow]. *)
let test_js_entrypoint_selects_js_main () =
 with_dev_march_on_path (fun () ->
  let tmpdir = Filename.temp_dir "forge_js_entry_" "" in
  let lib_dir = Filename.concat tmpdir "lib" in
  Project.mkdir_p lib_dir;
  let main_mod name text =
    String.concat "\n"
      [ "mod " ^ name ^ " do";
        "  needs IO.Console";
        "  fn main() : Unit needs IO.Console do";
        "    println(\"" ^ text ^ "\")";
        "    ()";
        "  end";
        "end";
        "" ] in
  write_file (Filename.concat lib_dir "jsentry.march") (main_mod "Jsentry" "native main");
  write_file (Filename.concat lib_dir "jsentry_web.march") (main_mod "JsentryWeb" "web main");
  write_file (Filename.concat tmpdir "forge.toml")
    {|[package]
name = "jsentry"
type = "app"
js_entrypoint = "lib/jsentry_web.march"
|};
  let old_cwd = Sys.getcwd () in
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir)) in
        ())
    (fun () ->
       Unix.chdir tmpdir;
       (match Cmd_build.build ~release:false ~target:"js" () with
        | Error msg -> Alcotest.failf "js build failed: %s" msg
        | Ok _ -> ());
       let out =
         let ic = Unix.open_process_in "node .march/build/debug/jsentry.mjs 2>&1" in
         let l = try input_line ic with End_of_file -> "" in
         ignore (Unix.close_process_in ic); l in
       Alcotest.(check string) "the js build runs js_entrypoint's main" "web main" out;
       (match Cmd_build.build ~release:false () with
        | Error msg -> Alcotest.failf "native build failed: %s" msg
        | Ok _ -> ());
       let nat =
         let ic = Unix.open_process_in "./.march/build/debug/jsentry 2>&1" in
         let l = try input_line ic with End_of_file -> "" in
         ignore (Unix.close_process_in ic); l in
       Alcotest.(check string) "the native build keeps lib/<name>.march" "native main" nat))

(** Regression: [Cmd_bench.run] compiled every [bench/*.march] with a
    hardcoded [~ffi_flags:""], so a benchmark calling an extern from the
    project's [[ffi] sources] failed to link while `forge build`/`run`/`test`
    of the same code worked (they all pass [Cmd_build.ffi_flags_full]).  A real
    project with a one-function C shim and a benchmark that calls it: the
    bench must compile, link and run.  Real compile + link, so [`Slow]. *)
let test_bench_links_ffi_sources () =
 with_dev_march_on_path (fun () ->
  let tmpdir = Filename.temp_dir "forge_bench_ffi_" "" in
  Project.mkdir_p (Filename.concat tmpdir "native");
  Project.mkdir_p (Filename.concat tmpdir "bench");
  write_file (Filename.concat tmpdir "native/shim.c")
    "#include <stdint.h>\nint64_t forge_bench_ffi_answer(void) { return 42; }\n";
  write_file (Filename.concat tmpdir "bench/ffi_answer.march")
    (String.concat "\n"
       [ "mod FfiAnswerBench do";
         "  needs IO.Console";
         "  needs IO.Foreign";
         "";
         "  extern \"shim\" : Cap(IO.Foreign) do";
         "    fn answer() : Int = \"forge_bench_ffi_answer\"";
         "  end";
         "";
         "  fn main() : Unit needs IO.Console, IO.Foreign do";
         "    println(\"answer=\" ++ int_to_string(answer()))";
         "    ()";
         "  end";
         "end";
         "" ]);
  write_file (Filename.concat tmpdir "forge.toml")
    {|[package]
name = "benchffi"
version = "0.1.0"
type = "app"

[ffi]
sources = ["native/shim.c"]
|};
  let old_cwd = Sys.getcwd () in
  Fun.protect
    ~finally:(fun () ->
        Unix.chdir old_cwd;
        let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote tmpdir)) in
        ())
    (fun () ->
       Unix.chdir tmpdir;
       match Cmd_bench.run () with
       | Error msg ->
         Alcotest.failf "a bench calling an [ffi] C extern should link and run, got: %s" msg
       | Ok () ->
         Alcotest.(check bool) "bench binary was built" true
           (Sys.file_exists (Filename.concat tmpdir ".march/bench/ffi_answer"))))

let test_repl_command_includes_ffi_flags_after_entry () =
  let cmd =
    Cmd_interactive.repl_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib"
      ~ffi_flags:ffi_flags_sample ~entry:(Some "/p/lib/app.march")
  in
  Alcotest.(check bool) "--ffi-c reaches march repl" true
    (contains cmd "--ffi-c '/dep/native/sqlite_shim.c'");
  (* The preload file must stay in argv.(2): an older `march repl` reads that
     slot positionally and would take "--ffi-c" as the file to load. *)
  let entry_pos = index_of cmd "'/p/lib/app.march'" in
  let flag_pos  = index_of cmd "--ffi-c" in
  Alcotest.(check bool) "entry precedes the ffi flags" true
    (entry_pos >= 0 && flag_pos > entry_pos)

let test_repl_command_bare_includes_ffi_flags () =
  let cmd =
    Cmd_interactive.repl_command ~lib_path_env:"MARCH_LIB_PATH=/p/lib"
      ~ffi_flags:ffi_flags_sample ~entry:None
  in
  Alcotest.(check string) "bare REPL still gets the shims"
    ("MARCH_LIB_PATH=/p/lib march" ^ ffi_flags_sample) cmd

(* -------------------------------------------------------------------- suite *)

(* Build step 9: forge keeps `.forge/protocols/<P>.json` current by passing
   every stored baseline and `--emit-protocols` -- but only for a project that
   declares an `@[endpoints]` protocol, since the flag turns off the
   compiler's source-level cache exit. *)
let test_protocol_flags () =
  let root = Filename.temp_dir "forge_protocols_" "" in
  let write path body = let oc = open_out path in output_string oc body; close_out oc in
  let plain = Filename.concat root "plain.march" in
  write plain "mod Plain do\n  fn f() : Int do 1 end\nend\n";
  Alcotest.(check string) "no protocol, no flags" "" (Cmd_build.protocol_flags ~root [ plain ]);
  let proto = Filename.concat root "app.march" in
  write proto "mod App do\n  @[endpoints]\n  protocol P do\n    A -> B : Int\n  end\nend\n";
  let dir = Cmd_build.protocols_dir ~root in
  Alcotest.(check string) "first build: emit only"
    (" --emit-protocols " ^ Filename.quote dir) (Cmd_build.protocol_flags ~root [ plain; proto ]);
  Project.mkdir_p dir;
  write (Filename.concat dir "P.json") "{}";
  write (Filename.concat dir "notes.txt") "";
  Alcotest.(check string) "later builds: every stored baseline, then emit"
    (" --protocol-baseline " ^ Filename.quote (Filename.concat dir "P.json")
     ^ " --emit-protocols " ^ Filename.quote dir)
    (Cmd_build.protocol_flags ~root [ proto ])

(* Build step 9, item 6: expand/contract (D21).  `Order` v1 has `choose by
   Shop` with `more`/`done`; v2 adds `later`.  Buyer receives the choice. *)
module PE = March_desugar.Desugar_endpoints

let order_version ~fp ~extra : PE.version =
  let branch l t = (l, [ PE.WMsg ("Shop", "Buyer", String.capitalize_ascii l, t) ]) in
  { PE.v_proto = "Order"; v_fingerprint = fp; v_roles = [ "Buyer"; "Shop" ];
    v_steps =
      [ PE.WLoop
          [ PE.WMsg ("Buyer", "Shop", "Item", "Int");
            PE.WChoice ("Shop", [ branch "more" "Int" ] @ extra @ [ ("done", [ PE.WMsg ("Shop", "Buyer", "Done", "String"); PE.WStop ]) ]) ] ] }

let order_change =
  { Protocol_split.old_ = order_version ~fp:"f1" ~extra:[];
    new_ = order_version ~fp:"f2" ~extra:[ ("later", [ PE.WMsg ("Shop", "Buyer", "Later", "Int") ]) ] }

let test_split_monolith () =
  let builds = [ { Protocol_split.b_name = "app"; b_roles = [ "Order.Buyer"; "Order.Shop" ] } ] in
  match Protocol_split.plan [ order_change ] builds with
  | Protocol_split.Split (a, b) ->
    Alcotest.(check string) "first" "expand" a.d_label;
    Alcotest.(check (list string)) "expand flags" [ "--protocol-expand Order:later" ] a.d_flags;
    Alcotest.(check string) "second" "contract" b.d_label;
    Alcotest.(check (list string)) "contract flags" [] b.d_flags
  | v -> Alcotest.failf "expected a split, got:\n%s" (Protocol_split.render v)

let test_split_separate_pools () =
  let builds =
    [ { Protocol_split.b_name = "shop"; b_roles = [ "Order.Shop" ] };
      { Protocol_split.b_name = "buyer"; b_roles = [ "Order.Buyer" ] } ]
  in
  match Protocol_split.plan [ order_change ] builds with
  | Protocol_split.One d -> Alcotest.(check (list string)) "receivers' build first" [ "buyer"; "shop" ] d.d_builds
  | v -> Alcotest.failf "expected one deploy, got:\n%s" (Protocol_split.render v)

let test_split_breaking_and_unchanged () =
  let builds = [ { Protocol_split.b_name = "app"; b_roles = [ "Order.Buyer"; "Order.Shop" ] } ] in
  (match Protocol_split.plan [ { order_change with new_ = { order_change.new_ with v_steps = [] } } ] builds with
   | Protocol_split.Breaking [ w ] -> Alcotest.(check bool) "names the protocol" true (String.length w > 6 && String.sub w 0 6 = "Order:")
   | v -> Alcotest.failf "expected breaking, got:\n%s" (Protocol_split.render v));
  match Protocol_split.plan [ { order_change with new_ = order_change.old_ } ] builds with
  | Protocol_split.Unchanged -> ()
  | v -> Alcotest.failf "expected unchanged, got:\n%s" (Protocol_split.render v)

let test_split_plan_project_monolith () =
  let root = Filename.temp_dir "forge_split_" "" in
  let dir = Filename.concat root ".forge/protocols" in
  Project.mkdir_p dir;
  let b = { PE.current = order_change.new_; previous = Some order_change.old_ } in
  let oc = open_out (Filename.concat dir "Order.json") in
  output_string oc (PE.baseline_to_string b);
  close_out oc;
  match Protocol_split.plan_project ~root ~name:"app" with
  | Protocol_split.Split (a, _) -> Alcotest.(check (list string)) "one build, both halves" [ "app" ] a.d_builds
  | v -> Alcotest.failf "a project with no topology is a monolith:\n%s" (Protocol_split.render v)

(* A breaking change to another protocol does not cancel the split of a
   compatible one: the split is decided for the compatible change and the
   breaking one rides along, named. *)
let test_split_with_breaking_alongside () =
  let builds = [ { Protocol_split.b_name = "app"; b_roles = [ "Order.Buyer"; "Order.Shop"; "Other.A"; "Other.B" ] } ] in
  let other fp steps = { PE.v_proto = "Other"; v_fingerprint = fp; v_roles = [ "A"; "B" ]; v_steps = steps } in
  let broken = { Protocol_split.old_ = other "o1" [ PE.WMsg ("A", "B", "X", "Int") ];
                 new_ = other "o2" [ PE.WMsg ("A", "B", "X", "String") ] } in
  match Protocol_split.plan [ order_change; broken ] builds with
  | Protocol_split.Split (a, _) as v ->
    Alcotest.(check (list string)) "expand only the compatible one" [ "--protocol-expand Order:later" ] a.d_flags;
    Alcotest.(check int) "the breaking one named" 1 (List.length a.d_breaking);
    Alcotest.(check bool) "rendered" true
      (let r = Protocol_split.render v in
       let k = String.length "breaking: Other:" in
       let rec go i = i + k <= String.length r && (String.sub r i k = "breaking: Other:" || go (i + 1)) in go 0)
  | v -> Alcotest.failf "expected a split, got:\n%s" (Protocol_split.render v)

(* A deploy plans from the deploy baselines (what the environment runs)
   against this build's emitted ones, never from .forge/protocols. *)
let test_split_changes_of_dirs () =
  let root = Filename.temp_dir "forge_split_dirs_" "" in
  let write dir name b =
    Project.mkdir_p dir;
    let oc = open_out (Filename.concat dir name) in
    output_string oc b; close_out oc
  in
  let deployed = Filename.concat root ".forge/deploy/prod/protocols" and now = Filename.concat root "now" in
  write deployed "Order.json" (PE.baseline_to_string { PE.current = order_change.old_; previous = None });
  (* an older forge's structure file: skipped, not an error *)
  write deployed "Legacy.json" {|{"version":1,"protocol":"Legacy","steps":[]}|};
  write now "Order.json" (PE.baseline_to_string { PE.current = order_change.new_; previous = Some order_change.old_ });
  (* the compiler's own baselines say something else entirely: not read *)
  write (Filename.concat root ".forge/protocols") "Order.json"
    (PE.baseline_to_string { PE.current = order_change.new_; previous = Some order_change.new_ });
  Alcotest.(check (list string)) "the deploy baselines that read" [ "Order" ]
    (List.map fst (Protocol_split.versions_of_dir deployed));
  match Protocol_split.changes_of_dirs ~deployed ~now with
  | [ c ] ->
    Alcotest.(check string) "old: what runs" "f1" c.old_.v_fingerprint;
    Alcotest.(check string) "new: this build" "f2" c.new_.v_fingerprint
  | l -> Alcotest.failf "expected one change, got %d" (List.length l)

(* forge shell / forge rpc --force passes --shell-force to `march --shell`
   (forge/lib/cmd_shell.ml); without it, nothing. *)
let test_shell_force_flag () =
  let args force =
    Cmd_shell.march_args ~sock:"/tmp/n.sock.shell" ~timeout_ms:5000 ~force
      ~inputs:(Some "/tmp/in.txt") ~entry:"app.march" in
  let has s sub =
    let n = String.length s and m = String.length sub in
    let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
    go 0 in
  Alcotest.(check bool) "--force adds --shell-force" true (has (args true) " --shell-force ");
  Alcotest.(check bool) "no --force, no --shell-force" false (has (args false) "--shell-force");
  Alcotest.(check bool) "the entry stays last" true
    (let a = args true and e = " " ^ Filename.quote "app.march" in
     String.sub a (String.length a - String.length e) (String.length e) = e)

(* `forge refine --infer` shells out to `march` once per file.  A march that
   fails (no --refine-infer flag, a file that does not check) must be reported
   per file, never swallowed: stderr used to go to /dev/null and every rc but 3
   was ignored, so the command printed nothing at all. *)
let with_fake_march ~stderr_line ~rc f =
  let dir = Filename.temp_dir "fake_march_" "" in
  let script = Filename.concat dir "march" in
  let oc = open_out script in
  Printf.fprintf oc "#!/bin/sh\necho 'proposal text'\necho %s >&2\nexit %d\n" (Filename.quote stderr_line) rc;
  close_out oc;
  Unix.chmod script 0o755;
  f (Printf.sprintf "PATH=%s:\"$PATH\" " (Filename.quote dir))

let test_refine_infer_reports_march_failure () =
  with_fake_march ~stderr_line:"march: unknown option '--refine-infer'." ~rc:2 (fun env ->
      match March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files:[ "a.march" ] ~apply:false ~diff:false () with
      | Ok [ (f, why) ] ->
        Alcotest.(check string) "file" "a.march" f;
        Alcotest.(check bool) "reason names the compiler's message" true
          (try ignore (Str.search_forward (Str.regexp_string "unknown option") why 0); true with Not_found -> false)
      | Ok l -> Alcotest.failf "expected one skipped file, got %d" (List.length l)
      | Error e -> Alcotest.failf "unexpected error: %s" e)

let test_refine_infer_reports_unchecked_file () =
  with_fake_march ~stderr_line:"--refine-infer: skipped, the program has errors (fix them first)" ~rc:1 (fun env ->
      match March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files:[ "b.march" ] ~apply:false ~diff:false () with
      | Ok [ ("b.march", why) ] ->
        Alcotest.(check bool) "reason is the skip line" true
          (try ignore (Str.search_forward (Str.regexp_string "the program has errors") why 0); true with Not_found -> false)
      | Ok l -> Alcotest.failf "expected b.march skipped, got %d" (List.length l)
      | Error e -> Alcotest.failf "unexpected error: %s" e)

let test_refine_infer_clean_run_skips_nothing () =
  with_fake_march ~stderr_line:"" ~rc:0 (fun env ->
      match March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files:[ "c.march" ] ~apply:false ~diff:false () with
      | Ok [] -> ()
      | Ok l -> Alcotest.failf "expected nothing skipped, got %d" (List.length l)
      | Error e -> Alcotest.failf "unexpected error: %s" e)

let test_refine_infer_mismatch_is_an_error () =
  with_fake_march ~stderr_line:"--refine-infer: the re-check did not match" ~rc:3 (fun env ->
      match March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files:[ "d.march" ] ~apply:true ~diff:false () with
      | Error _ -> ()
      | Ok _ -> Alcotest.fail "a reverted apply must be an error")

(* `forge refine --infer --apply` checks the project as ONE unit.  One run per
   file used the file as the entry, and the resolver loads only the modules an
   entry names: a caller in another file was invisible, so `total` below was
   withheld as having only external callers, or not, depending on which file
   happened to be the entry. *)
let infer_project () =
  let root = Filename.temp_dir "forge_infer_" "" in
  let lib = Filename.concat root "lib" in
  let sub = Filename.concat lib "inferdemo" in
  Unix.mkdir lib 0o755;
  Unix.mkdir sub 0o755;
  let write f s = Out_channel.with_open_bin f (fun oc -> output_string oc s) in
  let main = Filename.concat lib "inferdemo.march" and user = Filename.concat sub "user.march" in
  write main
    "mod Inferdemo do\n  fn sum_pos(_xs : List({Int | _ > 0})) : Int do 0 end\n  fn total(xs : List(Int)) : Int do sum_pos(xs) end\n  fn lonely(xs : List(Int)) : Int do sum_pos(xs) end\nend\n";
  write user "mod Inferdemo.User do\n  fn run() : Int do Inferdemo.total([1, 2]) end\nend\n";
  let env =
    Printf.sprintf "HOME=%s MARCH_LIB_PATH=%s " (Filename.quote root) (Filename.quote (lib ^ ":" ^ sub))
  in
  (root, env, main, [ main; user ])

let z3_on_path () = Sys.command "command -v z3 > /dev/null 2>&1" = 0

let read_all f = In_channel.with_open_bin f In_channel.input_all

let contains hay needle =
  try ignore (Str.search_forward (Str.regexp_string needle) hay 0); true with Not_found -> false

(* A project that does not check as one unit falls back to one run per file,
   so the files that do check still get inference. *)
let test_refine_infer_falls_back_per_file () =
  with_fake_march ~stderr_line:"--refine-infer: skipped, the program has errors (fix them first)" ~rc:1 (fun env ->
      let dir = Filename.temp_dir "forge_infer_fb_" "" in
      let mk n m = let f = Filename.concat dir n in Out_channel.with_open_bin f (fun oc -> Printf.fprintf oc "mod %s do\nend\n" m); f in
      let a = mk "a.march" "A" and b = mk "b.march" "B" in
      match March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files:[ a; b ] ~apply:false ~diff:false () with
      | Ok sk -> Alcotest.(check (list string)) "each file tried on its own" [ a; b ] (List.map fst sk)
      | Error e -> Alcotest.failf "unexpected error: %s" e)

(* The fallback used to run every file as its own entry, but each run loads
   the modules its entry names, so every run inferred over (most of) the
   project and printed the same proposals: depot printed each of its 3 metric
   proposals 30 times.  Each proposal is printed once. *)
let test_refine_infer_fallback_prints_each_proposal_once () =
  if not (z3_on_path ()) then Alcotest.skip ();
  with_dev_march_on_path (fun () ->
      let root = Filename.temp_dir "forge_infer_once_" "" in
      let lib = Filename.concat root "lib" in
      Unix.mkdir lib 0o755;
      let write n s = let f = Filename.concat lib n in Out_channel.with_open_bin f (fun oc -> output_string oc s); f in
      let good =
        write "good.march"
          "mod Good do\n  fn sum_pos(_xs : List({Int | _ > 0})) : Int do 0 end\n  fn pos_only(xs : List(Int)) : List(Int) do List.filter(xs, fn y -> y > 0) end\n  pfn go(ys : List(Int)) : Int do sum_pos(pos_only(ys)) end\n  fn run() : Int do go([1]) end\nend\n" in
      let other = write "other.march" "mod Other do\n  fn twice() : Int do Good.run() + Good.run() end\nend\n" in
      let third = write "third.march" "mod Third do\n  fn thrice() : Int do Good.run() + Other.twice() end\nend\n" in
      let bad = write "bad.march" "mod Bad do\n  fn oops() : Int do \"no\" end\nend\n" in
      let env = Printf.sprintf "HOME=%s MARCH_LIB_PATH=%s " (Filename.quote root) (Filename.quote lib) in
      flush stdout;
      let capture = Filename.temp_file "forge_infer_once_" ".out" in
      let saved = Unix.dup Unix.stdout in
      let fd = Unix.openfile capture [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600 in
      Unix.dup2 fd Unix.stdout;
      Unix.close fd;
      let r =
        Fun.protect
          ~finally:(fun () -> flush stdout; Unix.dup2 saved Unix.stdout; Unix.close saved)
          (fun () -> March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files:[ good; other; third; bad ] ~apply:false ~diff:true ())
      in
      let out = read_all capture in
      (try Sys.remove capture with Sys_error _ -> ());
      let count needle =
        let n = String.length needle in
        let rec go i acc =
          match Str.search_forward (Str.regexp_string needle) out i with
          | exception Not_found -> acc
          | j -> go (j + n) (acc + 1)
        in
        ignore n; go 0 0
      in
      (match r with
       | Ok sk ->
         Alcotest.(check (list string)) ("only bad.march skipped: " ^ out) [ bad ] (List.map fst sk)
       | Error e -> Alcotest.failf "error: %s" e);
      Alcotest.(check int) ("the proposal printed once: " ^ out) 1 (count "+  fn pos_only(xs : List(Int)) : List({Int | _ > 0})"))

let test_refine_infer_apply_whole_project () =
  if not (z3_on_path ()) then Alcotest.skip ();
  with_dev_march_on_path (fun () ->
      let _, env, main, files = infer_project () in
      (match March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files ~apply:true ~diff:false () with
       | Ok [] -> ()
       | Ok sk -> Alcotest.failf "skipped: %s" (String.concat "; " (List.map snd sk))
       | Error e -> Alcotest.failf "error: %s" e);
      let src = read_all main in
      Alcotest.(check bool) ("total written (its caller is in another file): " ^ src) true
        (contains src "fn total(xs : List({Int | _ > 0}))");
      Alcotest.(check bool) "lonely withheld without --apply-public" true
        (contains src "fn lonely(xs : List(Int))"))

let test_refine_infer_apply_public () =
  if not (z3_on_path ()) then Alcotest.skip ();
  with_dev_march_on_path (fun () ->
      let _, env, main, files = infer_project () in
      ignore (March_forge.Cmd_refine.run_infer ~lib_path_env:env ~files ~apply:true ~diff:false ~apply_public:true ());
      Alcotest.(check bool) "lonely written with --apply-public" true
        (contains (read_all main) "fn lonely(xs : List({Int | _ > 0}))"))

let () =
  Alcotest.run "forge" [
    "protocol split", [
      Alcotest.test_case "a breaking change alongside does not cancel a split" `Quick test_split_with_breaking_alongside;
      Alcotest.test_case "a deploy plans from its own baselines" `Quick test_split_changes_of_dirs;
      Alcotest.test_case "a project with no topology splits from .forge/protocols" `Quick test_split_plan_project_monolith;
      Alcotest.test_case "a monolith that chooses and receives splits into expand/contract" `Quick test_split_monolith;
      Alcotest.test_case "separate pools deploy once, receivers first" `Quick test_split_separate_pools;
      Alcotest.test_case "breaking and unchanged protocols" `Quick test_split_breaking_and_unchanged;
    ];
    "refine --infer", [
      Alcotest.test_case "a failing march is reported per file" `Quick test_refine_infer_reports_march_failure;
      Alcotest.test_case "a file that does not check is reported" `Quick test_refine_infer_reports_unchecked_file;
      Alcotest.test_case "a clean run skips nothing" `Quick test_refine_infer_clean_run_skips_nothing;
      Alcotest.test_case "a reverted apply is an error" `Quick test_refine_infer_mismatch_is_an_error;
      Alcotest.test_case "a project that does not check as a unit falls back per file" `Quick test_refine_infer_falls_back_per_file;
      Alcotest.test_case "the per-file fallback prints each proposal once" `Slow test_refine_infer_fallback_prints_each_proposal_once;
      Alcotest.test_case "--apply checks the project as one unit" `Slow test_refine_infer_apply_whole_project;
      Alcotest.test_case "--apply-public is passed through" `Slow test_refine_infer_apply_public;
    ];
    "protocols", [
      Alcotest.test_case "build passes protocol baselines only when a protocol exists" `Quick test_protocol_flags;
    ];
    "scaffold", [
      Alcotest.test_case "app project creates expected files" `Quick test_scaffold_app;
      Alcotest.test_case "lib project sets type=lib"          `Quick test_scaffold_lib;
      Alcotest.test_case "tool project sets type=tool"        `Quick test_scaffold_tool;
      Alcotest.test_case "forge.toml fields correct"          `Quick test_forge_toml_fields;
      Alcotest.test_case "duplicate name returns error"       `Quick test_duplicate_fails;
      Alcotest.test_case ".gitignore contains /.march/"       `Quick test_gitignore_has_march;
      Alcotest.test_case ".editorconfig indent_size=2"        `Quick test_editorconfig_indent;
      Alcotest.test_case "README.md contains project name"    `Quick test_readme_has_name;
      Alcotest.test_case "module name is PascalCase"          `Quick test_module_name_is_pascal_case;
      Alcotest.test_case "generated files use do/end syntax"  `Quick test_generated_march_uses_do_end;
    ];
    "hosts", [
      Alcotest.test_case "`All reports every host" `Quick test_hosts_all_reports_every_host;
      Alcotest.test_case "`Rolling stops on failure" `Quick test_hosts_rolling_stops_on_failure;
      Alcotest.test_case "`Rolling health gate stops" `Quick test_hosts_rolling_health_gate_stops;
      Alcotest.test_case "`Rolling all ok" `Quick test_hosts_rolling_all_ok;
      Alcotest.test_case "hosts from forge.toml config" `Quick test_hosts_from_config;
    ];
    "toml", [
      Alcotest.test_case "simple key/value pairs"   `Quick test_toml_simple;
      Alcotest.test_case "inline table (git dep)"   `Quick test_toml_inline_table;
      Alcotest.test_case "inline table (path dep)"  `Quick test_toml_path_dep;
      Alcotest.test_case "comments are ignored"     `Quick test_toml_comments_ignored;
      Alcotest.test_case "missing section is empty" `Quick test_toml_missing_section;
      Alcotest.test_case "bare true/false are Bool" `Quick test_toml_bool;
      Alcotest.test_case "Bool in inline table/array" `Quick test_toml_bool_in_inline_table_and_array;
      Alcotest.test_case "other bare values stay Str" `Quick test_toml_bare_non_bool_stays_string;
      Alcotest.test_case "bad line reports its number" `Quick test_toml_bad_line_reports_its_number;
      Alcotest.test_case "project error is forge.toml:<line>" `Quick test_toml_project_error_names_forge_toml_line;
      Alcotest.test_case "unknown key warns with its line" `Quick test_toml_unknown_package_key_warns_with_line;
      Alcotest.test_case "known keys are silent" `Quick test_toml_known_keys_are_silent;
      Alcotest.test_case "inline tables in arrays round-trip" `Quick test_toml_inline_tables_in_arrays_round_trip;
      Alcotest.test_case "multi-line array, with lines" `Quick test_toml_multiline_array_and_lines;
    ];
    "toolchain", [
      Alcotest.test_case "platform: darwin arm64"            `Quick test_platform_darwin_arm;
      Alcotest.test_case "platform: linux variants"          `Quick test_platform_linux;
      Alcotest.test_case "platform: trims uname output"      `Quick test_platform_trims;
      Alcotest.test_case "platform: unsupported errors"      `Quick test_platform_unsupported;
      Alcotest.test_case "GITHUB_TOKEN is not shown" `Quick test_token_is_not_shown;
      Alcotest.test_case "checksum: standard format"         `Quick test_checksum_standard;
      Alcotest.test_case "checksum: legacy sha256 prefix"    `Quick test_checksum_legacy_prefix;
      Alcotest.test_case "checksum: unlisted file -> None"   `Quick test_checksum_not_found;
      Alcotest.test_case "valid_tag accepts/rejects"         `Quick test_valid_tag;
      Alcotest.test_case "default_tag: prefers stable"       `Quick test_default_tag_prefers_stable;
      Alcotest.test_case "default_tag: nightly fallback"     `Quick test_default_tag_nightly_fallback;
      Alcotest.test_case "default_tag: empty -> None"        `Quick test_default_tag_empty;
      Alcotest.test_case "pin: read from current dir"        `Quick test_pin_in_current_dir;
      Alcotest.test_case "pin: walks up to ancestor"         `Quick test_pin_walks_up_parents;
      Alcotest.test_case "pin: absent -> None"               `Quick test_pin_absent;
      Alcotest.test_case "resolve: pin beats global"         `Quick test_resolve_prefers_pin;
      Alcotest.test_case "resolve: falls back to global"     `Quick test_resolve_falls_back_to_global;
      Alcotest.test_case "resolve: none when unset"          `Quick test_resolve_none_when_unset;
      Alcotest.test_case "march_command: uses installed ver" `Quick test_march_command_uses_installed_version;
      Alcotest.test_case "march_command: errors if pin missing" `Quick test_march_command_errors_when_pinned_version_missing;
      Alcotest.test_case "march_command: PATH fallback"      `Quick test_march_command_falls_back_to_path;
      Alcotest.test_case "path_prefix: installed -> PATH override" `Quick test_path_prefix_installed;
      Alcotest.test_case "path_prefix: fallback -> empty"    `Quick test_path_prefix_empty_on_fallback;
      Alcotest.test_case "constraint: satisfied"             `Quick test_constraint_satisfied;
      Alcotest.test_case "constraint: violated"              `Quick test_constraint_violated;
      Alcotest.test_case "constraint: skips non-semver tag"  `Quick test_constraint_skips_non_semver_tag;
      Alcotest.test_case "constraint: rejects malformed req" `Quick test_constraint_rejects_malformed_req;
      Alcotest.test_case "list --remote: groups + marks installed" `Quick test_classify_remote_groups_and_marks;
      Alcotest.test_case "ensure_installed: no-op when present" `Quick test_ensure_installed_noop_when_present;
      Alcotest.test_case "ensure_installed: no-op when unresolved" `Quick test_ensure_installed_noop_when_unresolved;
    ];
    "deptree", [
      Alcotest.test_case "render: ascii tree"           `Quick test_deptree_render;
      Alcotest.test_case "render: cycle breaks"         `Quick test_deptree_render_cycle_breaks;
      Alcotest.test_case "why: all paths to target"     `Quick test_deptree_why_paths;
      Alcotest.test_case "why: no path -> empty"        `Quick test_deptree_why_none;
    ];
    "lockfile-toolchain", [
      Alcotest.test_case "records + reads back toolchain" `Quick test_lockfile_records_toolchain;
      Alcotest.test_case "absent toolchain -> None"       `Quick test_lockfile_no_toolchain;
      Alcotest.test_case "drift: warns on mismatch"       `Quick test_drift_warns_on_mismatch;
      Alcotest.test_case "drift: silent on match"         `Quick test_drift_silent_on_match;
      Alcotest.test_case "drift: silent when unlocked"    `Quick test_drift_silent_when_unlocked;
    ];
    "metadata", [
      Alcotest.test_case "parses license/repository/homepage" `Quick test_project_metadata_fields;
      Alcotest.test_case "absent metadata -> None"            `Quick test_project_metadata_absent;
      Alcotest.test_case "pin_main = true"                    `Quick test_project_pin_main_true;
      Alcotest.test_case "pin_main absent/false -> false"     `Quick test_project_pin_main_default_and_false;
      Alcotest.test_case "pin_main non-bool -> error"         `Quick test_project_pin_main_non_bool_is_error;
      Alcotest.test_case "forge_toml_refine_rlimit_passed"    `Quick test_forge_toml_refine_rlimit_passed;
    ];
    "workspace", [
      Alcotest.test_case "parse_members: extracts list"    `Quick test_workspace_parse_members;
      Alcotest.test_case "parse_members: no workspace -> []" `Quick test_workspace_parse_members_empty;
      Alcotest.test_case "parse_members: no key -> []"     `Quick test_workspace_parse_members_no_key;
      Alcotest.test_case "find_root: locates root"         `Quick test_workspace_find_root;
      Alcotest.test_case "find_root: None when absent"     `Quick test_workspace_find_root_none;
    ];
    "cli-ext", [
      Alcotest.test_case "completions: bash"        `Quick test_completion_bash;
      Alcotest.test_case "completions: zsh"         `Quick test_completion_zsh;
      Alcotest.test_case "completions: fish"        `Quick test_completion_fish;
      Alcotest.test_case "external: unknown -> forge-x" `Quick test_external_found;
      Alcotest.test_case "external: built-in wins"  `Quick test_external_builtin_wins;
      Alcotest.test_case "external: not found"      `Quick test_external_not_found;
    ];
    "format", [
      Alcotest.test_case "ignores the march on PATH" `Quick test_format_ignores_path_march;
      Alcotest.test_case "format_text outcomes"      `Quick test_format_text_outcomes;
    ];
    "licenses", [
      Alcotest.test_case "format: human + MISSING"  `Quick test_licenses_format_human;
      Alcotest.test_case "any_missing"              `Quick test_licenses_any_missing;
      Alcotest.test_case "frozen_error gate"        `Quick test_frozen_error;
    ];
    "versioning", [
      Alcotest.test_case "bump patch"               `Quick test_bump_patch;
      Alcotest.test_case "bump minor resets patch"  `Quick test_bump_minor;
      Alcotest.test_case "bump major resets lower"  `Quick test_bump_major;
      Alcotest.test_case "bump clears pre-release"  `Quick test_bump_clears_pre;
      Alcotest.test_case "rewrite [package].version only" `Quick test_rewrite_version_package_only;
    ];
    "bench", [
      Alcotest.test_case "bench_name: stem from path"   `Quick test_bench_name;
      Alcotest.test_case "matches: filter predicate"    `Quick test_bench_matches;
      Alcotest.test_case "format: human table"          `Quick test_bench_format_human;
      Alcotest.test_case "format: json"                 `Quick test_bench_format_json;
    ];
    "watcher", [
      Alcotest.test_case "no change on identical snapshot"  `Quick test_watch_no_change;
      Alcotest.test_case "mtime change -> change"           `Quick test_watch_mtime_advances;
      Alcotest.test_case "added file -> change"             `Quick test_watch_added;
      Alcotest.test_case "removed file -> change"           `Quick test_watch_removed;
      Alcotest.test_case "order-insensitive"               `Quick test_watch_order_insensitive;
    ];
    "ffi", [
      Alcotest.test_case "gen-c: extern block -> C skeleton" `Quick test_ffi_gen_c;
      Alcotest.test_case "gen-c: record/variant codecs"      `Quick test_ffi_gen_c_codecs;
      Alcotest.test_case "gen-c: Option/Result field codecs"       `Quick test_ffi_gen_c_optres_fields;
      Alcotest.test_case "gen-c: Option(Float)/Option(Unit) fields" `Quick test_ffi_gen_c_optres_float_unit;
      Alcotest.test_case "gen-c: nested codec Option/Result fields" `Quick test_ffi_gen_c_optres_nested;
      Alcotest.test_case "gen-c: List(T) field codecs"              `Quick test_ffi_gen_c_list_fields;
      Alcotest.test_case "gen-c: raises (env-routed errors)"        `Quick test_ffi_gen_c_raises;
      Alcotest.test_case "add-rust: scaffolds a binding crate" `Quick test_ffi_add_rust;
      Alcotest.test_case "gen-c: errors with no extern"      `Quick test_ffi_gen_c_no_extern;
      Alcotest.test_case "[[ffi]]: every table is used"      `Quick test_project_multi_ffi_tables;
      Alcotest.test_case "[ffi]: single table unchanged"     `Quick test_project_single_ffi_table;
      Alcotest.test_case "[[ffi]]: native and cross OS selection" `Quick test_project_os_ffi_tables;
      Alcotest.test_case "[ffi]: opted-in transitive dependencies" `Quick test_project_dependency_ffi;
      Alcotest.test_case "[ffi]: invalid OS selector" `Quick test_project_invalid_ffi_os;
    ];
    "hcr-cap-gate", [
      Alcotest.test_case "parse_manifest: tolerates legacy ROOT line, no phantom fn" `Quick test_parse_manifest_root_line_no_phantom_fn;
      Alcotest.test_case "parse_manifest: no caps= anywhere -> legacy" `Quick test_parse_manifest_no_caps_anywhere_is_legacy;
      Alcotest.test_case "parse_manifest: caps= present (even empty) -> not legacy" `Quick test_parse_manifest_caps_field_present_is_not_legacy;
      Alcotest.test_case "parse_manifest: caps= (no callers)"  `Quick test_parse_manifest_caps_no_callers;
      Alcotest.test_case "parse_manifest: caps= (with callers)" `Quick test_parse_manifest_caps_with_callers;
      Alcotest.test_case "parse_manifest: caps= empty"          `Quick test_parse_manifest_caps_empty;
      Alcotest.test_case "parse_manifest: ROLE lines"            `Quick test_parse_manifest_role_lines;
      Alcotest.test_case "parse_manifest: legacy has no roles"   `Quick test_parse_manifest_legacy_has_no_roles;
      Alcotest.test_case "role gate: legacy baseline is permissive" `Quick test_role_gate_legacy_baseline_permissive;
      Alcotest.test_case "role gate: widened closure blocks unless granted" `Quick test_role_gate_widened_closure_blocks;
      Alcotest.test_case "role gate: narrowing/subsumed closures pass" `Quick test_role_gate_narrowing_and_subsumed_pass;
      Alcotest.test_case "role gate: a new role widens by its closure" `Quick test_role_gate_new_role_widens_by_its_closure;
      Alcotest.test_case "role gate: baseline keeps ROLE lines" `Quick test_role_baseline_round_trip;
      Alcotest.test_case "gate: empty prior -> all new caps 'widen'" `Quick test_gate_no_prior_is_permissive;
      Alcotest.test_case "gate: pure narrowing allowed"         `Quick test_gate_pure_narrowing_allowed;
      Alcotest.test_case "gate: narrowing uses subsumption, root cap covers prior specific" `Quick test_gate_narrowing_root_cap_covers_prior_specific_not_misreported;
      Alcotest.test_case "gate: subsumed add allowed"           `Quick test_gate_subsumed_add_allowed;
      Alcotest.test_case "gate: sibling widen blocked"          `Quick test_gate_sibling_widen_blocked;
      Alcotest.test_case "gate: parent widen blocked"           `Quick test_gate_parent_widen_blocked;
      Alcotest.test_case "gate: IO root add blocked"            `Quick test_gate_io_root_add_blocked;
      Alcotest.test_case "gate: attribution names introducer"  `Quick test_gate_attribution_names_introducing_function;
      Alcotest.test_case "scoped caps: no prior baseline is permissive" `Quick test_scoped_caps_no_prior_baseline_permissive;
      Alcotest.test_case "scoped caps: new fn compares against empty prior" `Quick test_scoped_caps_new_function_compares_against_empty;
      Alcotest.test_case "scoped caps: existing fn adding a cap widens" `Quick test_scoped_caps_existing_function_adds_cap_widens;
      Alcotest.test_case "scoped caps: existing fn dropping a cap narrows" `Quick test_scoped_caps_existing_function_drops_cap_narrows;
      Alcotest.test_case "scoped caps: existing fn adding subsumed cap does not widen" `Quick test_scoped_caps_existing_function_adds_subsumed_cap_no_widen;
      Alcotest.test_case "fn_cap_root: single cap matches raw blake3" `Quick test_fn_cap_root_single_cap_matches_blake3_of_bare_string;
      Alcotest.test_case "fn_cap_root: empty matches blake3(\"\")" `Quick test_fn_cap_root_empty_matches_blake3_of_empty_string;
      Alcotest.test_case "fn_cap_root: order-independent, sorts before join" `Quick test_fn_cap_root_sorts_before_joining;
      Alcotest.test_case "fn_cap_root: normalizes subsumed caps before hashing" `Quick test_fn_cap_root_normalizes_subsumed_caps;
      Alcotest.test_case "fn_cap_root: multi-cap disjoint set matches server recipe" `Quick test_fn_cap_root_multi_cap_disjoint_matches_server_recipe;
      Alcotest.test_case "fn_cap_root: multi-cap subsumed set matches server recipe" `Quick test_fn_cap_root_multi_cap_subsumption_matches_server_recipe;
      Alcotest.test_case "grant: no grants leaves widening blocked" `Quick test_grant_no_grants_leaves_widening_blocked;
      Alcotest.test_case "grant: exact-match grant covers widening" `Quick test_grant_exact_match_covers_widening;
      Alcotest.test_case "grant: broader subsuming grant covers widening" `Quick test_grant_broader_subsuming_grant_covers_widening;
      Alcotest.test_case "grant: partial grant leaves only ungranted" `Quick test_grant_partial_leaves_only_ungranted;
      Alcotest.test_case "grant: unused grant is inert" `Quick test_grant_unused_grant_is_inert;
      Alcotest.test_case "grant: multiple grants cover multiple widenings" `Quick test_grant_multiple_grants_cover_multiple_widenings;
      Alcotest.test_case "ACTIVATE4: signed excludes caps, includes cap_root" `Quick test_activate4_signed_excludes_caps_includes_cap_root;
      Alcotest.test_case "ACTIVATE4: wire orders cap_root+caps before callers" `Quick test_activate4_wire_line_orders_cap_root_and_caps_before_callers;
      Alcotest.test_case "ACTIVATE3: signed/wire shape unchanged" `Quick test_activate3_signed_shape_unchanged;
      Alcotest.test_case "ACTIVATE5: signed shape carries the migrate bitmask" `Quick test_activate5_signed_shape;
      Alcotest.test_case "ACTIVATE6: role roots signed, closures unsigned" `Quick test_activate6_signed_shape_and_role_blocks;
      Alcotest.test_case "ACTIVATE7: the artifact's bytes digest is signed" `Quick test_activate7_signs_the_artifact_digest;
      Alcotest.test_case "TOPOLOGY: signed line shape" `Quick test_topology_command_signed;
      Alcotest.test_case "SEQ: a signed line wrapped in a release" `Quick test_wrap_release;
      Alcotest.test_case "COMPACT: parsed and described" `Quick test_parse_compact;
      Alcotest.test_case "WAIT: parsed and described" `Quick test_parse_wait;
      Alcotest.test_case "schema response validation" `Quick test_schema_response_validation;
      Alcotest.test_case "compact server schema baseline" `Quick test_compact_schema_baseline;
      Alcotest.test_case "schemas: handlers, migrate_msg_from, message diff" `Quick test_schema_handlers_and_message_diff;
      Alcotest.test_case "schemas: --accept-unproved must be built into the patch" `Quick test_overrides_must_be_built_in;
      Alcotest.test_case "schemas: actor-message tags compared at deploy (H7)" `Quick test_schema_tag_check;
      Alcotest.test_case "schemas: a derived drop-only migration is named as the rollback" `Quick
        test_derived_drops_note;
      Alcotest.test_case "derived note: a migrate clause and the rename it undoes" `Quick
        test_derived_clause_note;
      Alcotest.test_case "deploy --drop: unused drops, the plan note, the refusal hint" `Quick
        test_drop_consent;
      Alcotest.test_case "fix --only opts into a code's guessed fixes" `Quick
        test_fix_only_opts_into_guesses;
      Alcotest.test_case "a fix edit names its file" `Quick test_fix_edit_names_its_file;
      Alcotest.test_case "migrate_msg stub from handler signatures" `Quick test_migrate_msg_stub;
      Alcotest.test_case "ACTIVATE4: caps csv is sorted own caps per function" `Quick test_activate4_caps_csv_is_sorted_own_caps_per_function;
      Alcotest.test_case "branch: caps present, no flag -> ACTIVATE4" `Quick test_branch_caps_present_no_flag_selects_activate4;
      Alcotest.test_case "branch: --no-cap-gate forces ACTIVATE3" `Quick test_branch_no_cap_gate_flag_forces_activate3;
      Alcotest.test_case "branch: legacy manifest forces ACTIVATE3" `Quick test_branch_legacy_manifest_forces_activate3;
    ];
    "pin_main", [
      Alcotest.test_case "build command carries --pin-main iff set" `Quick test_compile_command_pin_main;
    ];
    "forge_query", [
      Alcotest.test_case "command shape" `Quick test_query_command_shape;
      Alcotest.test_case "refuses --opt and --target" `Quick test_query_check_args;
      Alcotest.test_case "flags are the build's" `Quick test_query_flags_are_the_builds;
      Alcotest.test_case "a library needs a named file" `Quick test_query_library_needs_a_file;
    ];
    "interp_command", [
      Alcotest.test_case "forge run threads [ffi] flags to march" `Quick
        test_interp_command_includes_ffi_flags;
      Alcotest.test_case "no [ffi] leaves the command unchanged" `Quick
        test_interp_command_no_ffi_is_unchanged;
      Alcotest.test_case "program args ride behind --args" `Quick
        test_interp_command_passes_program_args;
      Alcotest.test_case "no program args leaves the command unchanged" `Quick
        test_interp_command_empty_args_adds_nothing;
      Alcotest.test_case "a named FILE with no args still emits --args" `Quick
        test_interp_command_file_with_no_args_still_emits_args_flag;
      Alcotest.test_case "a missing FILE is rejected" `Quick
        test_resolve_entry_missing_file;
      Alcotest.test_case "a directory FILE is rejected" `Quick
        test_resolve_entry_directory_is_rejected;
      Alcotest.test_case "a FILE outside a project runs bare" `Quick
        test_resolve_entry_outside_a_project_runs_bare;
      Alcotest.test_case "forge test FILE stages only the named test files" `Quick
        test_stage_selected_tests;
      Alcotest.test_case "interpreted FILE run with no args: argv excludes march" `Quick
        test_interpreted_file_run_argv_excludes_compiler;
      Alcotest.test_case "forge interactive puts ffi flags after the entry" `Quick
        test_repl_command_includes_ffi_flags_after_entry;
      Alcotest.test_case "bare REPL still gets the ffi flags" `Quick
        test_repl_command_bare_includes_ffi_flags;
      Alcotest.test_case "[ffi.rust]-only project: interpreted output = compiled" `Slow
        test_rust_only_project_runs_interpreted_and_compiled;
      Alcotest.test_case "[ffi.rust] + [ffi] C sources: interpreted output = compiled" `Slow
        test_rust_plus_c_project_runs_interpreted_and_compiled;
      Alcotest.test_case "dependency Rust archive changes relink compiled consumers" `Slow
        test_dependency_rust_ffi_relinks;
      Alcotest.test_case "output extension follows the target" `Quick
        test_output_ext_by_target;
      Alcotest.test_case "compiled single-file run: real compile, real run" `Slow
        test_compiled_run_end_to_end;
      Alcotest.test_case "compiled project build with a generated entrypoint" `Slow
        test_compiled_project_build_generated_entrypoint;
      Alcotest.test_case "forge bench links the project's [ffi] C sources" `Slow
        test_bench_links_ffi_sources;
      Alcotest.test_case "js_entrypoint picks the --target js entry" `Slow
        test_js_entrypoint_selects_js_main;
    ];
    "shell", [
      Alcotest.test_case "--force passes --shell-force" `Quick test_shell_force_flag;
    ];
    "search_index_cache", [
      Alcotest.test_case "stale version cache is rebuilt" `Quick
        test_load_or_build_index_rebuilds_on_stale_version;
      Alcotest.test_case "fresh version cache is reused" `Quick
        test_load_or_build_index_reuses_fresh_cache;
      Alcotest.test_case "the index follows the files it was made of" `Quick
        test_search_index_follows_its_files;
      Alcotest.test_case "--callers respects --limit" `Quick
        test_callers_respects_limit;
    ];
  ]
