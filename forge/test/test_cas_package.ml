(** Tests for the package CAS — canonical archive, hashing, integrity. *)

open March_forge

(* ------------------------------------------------------------------ *)
(*  Helpers                                                            *)
(* ------------------------------------------------------------------ *)

let write_file path content =
  let oc = open_out path in
  output_string oc content;
  close_out oc

let mkdir path =
  try Unix.mkdir path 0o755
  with Unix.Unix_error (Unix.EEXIST, _, _) -> ()

let with_temp_dir f =
  let d = Filename.temp_dir "test_cas_" "" in
  Fun.protect ~finally:(fun () ->
      let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote d)) in ())
    (fun () -> f d)

(** Create a minimal package directory structure. *)
let make_package dir files =
  List.iter (fun (rel_path, content) ->
      let abs = Filename.concat dir rel_path in
      let abs_dir = Filename.dirname abs in
      let _ = Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote abs_dir)) in
      write_file abs content
    ) files

(* ------------------------------------------------------------------ *)
(*  Canonical archive                                                  *)
(* ------------------------------------------------------------------ *)

let test_collect_files_sorted () =
  with_temp_dir (fun d ->
      write_file (Filename.concat d "b.march") "mod B do end";
      write_file (Filename.concat d "a.march") "mod A do end";
      mkdir (Filename.concat d "lib");
      write_file (Filename.concat d "lib/c.march") "mod C do end";
      let files = Resolver_cas_package.collect_files d in
      (* Should be sorted: a.march, b.march, lib/c.march *)
      Alcotest.(check (list string)) "sorted lexicographic"
        ["a.march"; "b.march"; "lib/c.march"] files)

let test_collect_files_skips_git () =
  with_temp_dir (fun d ->
      write_file (Filename.concat d "main.march") "mod Main do end";
      mkdir (Filename.concat d ".git");
      write_file (Filename.concat d ".git/HEAD") "ref: refs/heads/main";
      let files = Resolver_cas_package.collect_files d in
      Alcotest.(check (list string)) "no .git files" ["main.march"] files)

let test_hash_deterministic () =
  with_temp_dir (fun d ->
      make_package d [
        ("lib/main.march", "mod Main do\nfn main() do IO.print \"hello\" end\nend");
        ("forge.toml", "[package]\nname = \"myapp\"\nversion = \"1.0.0\"\n");
      ];
      let h1 = Resolver_cas_package.hash_directory d in
      let h2 = Resolver_cas_package.hash_directory d in
      Alcotest.(check string) "deterministic" h1 h2;
      Alcotest.(check bool) "sha256 prefix"
        true (String.length h1 > 7 && String.sub h1 0 7 = "sha256:"))

let test_hash_changes_with_content () =
  with_temp_dir (fun d1 ->
      with_temp_dir (fun d2 ->
          make_package d1 [("main.march", "mod A do end")];
          make_package d2 [("main.march", "mod B do end")];
          let h1 = Resolver_cas_package.hash_directory d1 in
          let h2 = Resolver_cas_package.hash_directory d2 in
          Alcotest.(check bool) "different content → different hash" true (h1 <> h2)))

let test_hash_stable_across_order () =
  (* Add files in different order — same content = same hash *)
  with_temp_dir (fun d1 ->
      with_temp_dir (fun d2 ->
          make_package d1 [("a.march", "A"); ("b.march", "B")];
          make_package d2 [("b.march", "B"); ("a.march", "A")];
          (* Since we sort before hashing, both archives should be identical *)
          let h1 = Resolver_cas_package.hash_directory d1 in
          let h2 = Resolver_cas_package.hash_directory d2 in
          Alcotest.(check string) "sorted → same hash" h1 h2))

let test_hash_ignores_git_dir () =
  with_temp_dir (fun d ->
      make_package d [("lib/main.march", "mod Main do end")];
      let h1 = Resolver_cas_package.hash_directory d in
      (* Add a .git directory with junk *)
      mkdir (Filename.concat d ".git");
      write_file (Filename.concat d ".git/COMMIT_EDITMSG") "some commit message";
      let h2 = Resolver_cas_package.hash_directory d in
      Alcotest.(check string) ".git excluded from hash" h1 h2)

(* macOS AppleDouble `._*` files. GNU tar on Linux extracts them from a
   tarball packed on macOS as regular files; bsdtar on macOS never does. The
   tree hash must not see them, or the same tarball hashes differently per
   platform (ForgePM/forgepm#107). *)
let appledouble_bytes = "\x00\x05\x16\x07\x00\x02\x00\x00Mac OS X        \x00\x00"

let clean_files = [
  ("forge.toml", "[package]\nname = \"pkg\"\nversion = \"1.0.0\"\n");
  ("README.md", "# pkg\n");
  ("lib/pkg.march", "mod Pkg do end");
]

let dirty_files = clean_files @ [
  ("._README.md", appledouble_bytes);
  ("._forge.toml", appledouble_bytes);
  ("._lib", appledouble_bytes);
  ("lib/._pkg.march", appledouble_bytes);
]

(* A link that leads nowhere ended the walk of its directory, so a file listed
   after it could change and the hash stayed the same.  Which files those were
   depended on the directory's order, so every one is tried. *)
let test_dangling_link_hides_nothing () =
  with_temp_dir (fun d ->
      let names = List.init 12 (Printf.sprintf "f%d") in
      List.iter (fun n -> write_file (Filename.concat d n) "one") names;
      Unix.symlink "nowhere" (Filename.concat d "link");
      let before = Resolver_cas_package.hash_directory d in
      Alcotest.(check int) "every file and the link" 13
        (List.length (Resolver_cas_package.collect_files d));
      List.iter (fun n ->
          write_file (Filename.concat d n) "two";
          Alcotest.(check bool) (n ^ " changed: the hash changes") true
            (Resolver_cas_package.hash_directory d <> before);
          write_file (Filename.concat d n) "one") names)

let test_appledouble_not_collected () =
  with_temp_dir (fun d ->
      make_package d dirty_files;
      Alcotest.(check (list string)) "no ._ files"
        ["README.md"; "forge.toml"; "lib/pkg.march"]
        (Resolver_cas_package.collect_files d))

let test_appledouble_hash_equals_clean () =
  with_temp_dir (fun clean ->
      with_temp_dir (fun dirty ->
          make_package clean clean_files;
          make_package dirty dirty_files;
          Alcotest.(check string) "tree with ._ files hashes like the tree without"
            (Resolver_cas_package.hash_directory clean)
            (Resolver_cas_package.hash_directory dirty)))

(* A name that merely contains "._" is an ordinary file and is counted. *)
let test_appledouble_only_prefix () =
  with_temp_dir (fun d ->
      make_package d [ ("a._b", "x"); ("lib/c._d.march", "mod C do end") ];
      Alcotest.(check (list string)) "kept" ["a._b"; "lib/c._d.march"]
        (Resolver_cas_package.collect_files d))

(* The old hash (files counted) is still computable, to recognise a lockfile
   an older forge wrote on Linux; it differs from the real one. *)
let test_appledouble_legacy_hash () =
  with_temp_dir (fun d ->
      make_package d dirty_files;
      Alcotest.(check int) "legacy walk counts them" 7
        (List.length (Resolver_cas_package.collect_files ~appledouble:true d));
      Alcotest.(check bool) "legacy hash differs" true
        (Resolver_cas_package.hash_directory ~appledouble:true d
         <> Resolver_cas_package.hash_directory d))

(* ------------------------------------------------------------------ *)
(*  CAS store / retrieve / verify                                      *)
(* ------------------------------------------------------------------ *)

let test_store_and_lookup () =
  (* Override HOME to an isolated tmp dir for CAS *)
  with_temp_dir (fun tmp_home ->
      let old_home = try Some (Sys.getenv "HOME") with Not_found -> None in
      Unix.putenv "HOME" tmp_home;
      Fun.protect ~finally:(fun () ->
          match old_home with
          | Some h -> Unix.putenv "HOME" h
          | None   -> ())
        (fun () ->
           with_temp_dir (fun pkg_dir ->
               make_package pkg_dir [("lib/main.march", "mod Pkg do end")];
               let hash = Resolver_cas_package.store_directory
                   ~name:"mypkg" ~source:"git:example.com/mypkg" pkg_dir in
               (* Should be findable *)
               Alcotest.(check bool) "lookup succeeds"
                 true (Resolver_cas_package.lookup hash <> None))))

let test_store_idempotent () =
  with_temp_dir (fun tmp_home ->
      let old_home = try Some (Sys.getenv "HOME") with Not_found -> None in
      Unix.putenv "HOME" tmp_home;
      Fun.protect ~finally:(fun () ->
          match old_home with
          | Some h -> Unix.putenv "HOME" h
          | None   -> ())
        (fun () ->
           with_temp_dir (fun pkg_dir ->
               make_package pkg_dir [("lib/main.march", "mod Pkg do end")];
               let h1 = Resolver_cas_package.store_directory pkg_dir in
               let h2 = Resolver_cas_package.store_directory pkg_dir in
               Alcotest.(check string) "idempotent hash" h1 h2)))

let test_verify_intact () =
  with_temp_dir (fun tmp_home ->
      let old_home = try Some (Sys.getenv "HOME") with Not_found -> None in
      Unix.putenv "HOME" tmp_home;
      Fun.protect ~finally:(fun () ->
          match old_home with
          | Some h -> Unix.putenv "HOME" h
          | None   -> ())
        (fun () ->
           with_temp_dir (fun pkg_dir ->
               make_package pkg_dir [("lib/main.march", "mod Pkg do end")];
               let hash = Resolver_cas_package.store_directory pkg_dir in
               match Resolver_cas_package.verify hash with
               | Ok ()   -> ()
               | Error e -> Alcotest.fail ("verify failed: " ^ e))))

let test_verify_detects_tampering () =
  with_temp_dir (fun tmp_home ->
      let old_home = try Some (Sys.getenv "HOME") with Not_found -> None in
      Unix.putenv "HOME" tmp_home;
      Fun.protect ~finally:(fun () ->
          match old_home with
          | Some h -> Unix.putenv "HOME" h
          | None   -> ())
        (fun () ->
           with_temp_dir (fun pkg_dir ->
               make_package pkg_dir [("lib/main.march", "mod Pkg do end")];
               let hash = Resolver_cas_package.store_directory pkg_dir in
               (* Tamper with the archive *)
               (match Resolver_cas_package.lookup hash with
                | None -> Alcotest.fail "package not found"
                | Some archive_path ->
                  (* Append junk to corrupt the archive *)
                  let oc = open_out_gen [Open_append; Open_binary] 0o644 archive_path in
                  output_string oc "TAMPERED";
                  close_out oc);
               match Resolver_cas_package.verify hash with
               | Error _ -> ()   (* expected: tampering detected *)
               | Ok ()   -> Alcotest.fail "expected verify to fail on tampered archive")))

(* ------------------------------------------------------------------ *)
(*  Archive task lib paths (MARCH_LIB_PATH assembly)                    *)
(* ------------------------------------------------------------------ *)

let canon p = try Unix.realpath p with Unix.Unix_error _ -> p

(** [paths] contains [expected] up to symlink/`..` normalisation. *)
let mem_canon expected paths =
  let e = canon expected in
  List.exists (fun p -> canon p = e) paths

let test_lib_paths_include_config_and_generated () =
  with_temp_dir (fun d ->
      make_package d [
        ("lib/main.march", "mod Main do end");
        ("forge/task.march", "mod Task do end");
        ("config/config.march", "mod Config do end");
        (".forge/generated/gen.march", "mod Gen do end");
      ];
      let paths = Archive_store.lib_paths_for_root d in
      let has sub = mem_canon (Filename.concat d sub) paths in
      Alcotest.(check bool) "lib/ on path"             true (has "lib");
      Alcotest.(check bool) "forge/ on path"           true (has "forge");
      Alcotest.(check bool) "config/ on path"          true (has "config");
      Alcotest.(check bool) ".forge/generated on path" true (has ".forge/generated"))

let test_lib_paths_omit_missing_dirs () =
  with_temp_dir (fun d ->
      make_package d [("lib/main.march", "mod Main do end")];
      let paths = Archive_store.lib_paths_for_root d in
      List.iter (fun p ->
          Alcotest.(check bool) (p ^ " exists") true (Sys.file_exists p))
        paths)

let test_dep_lib_paths_transitive () =
  with_temp_dir (fun d ->
      make_package d [
        ("a/forge.toml", "[package]\nname = \"a\"\n\n[deps]\nb = { path = \"../b\" }\n");
        ("a/lib/a.march", "mod A do end");
        ("b/forge.toml", "[package]\nname = \"b\"\n\n[deps]\nc = { path = \"../c\" }\n");
        ("b/lib/b.march", "mod B do end");
        ("c/forge.toml", "[package]\nname = \"c\"\n");
        ("c/lib/c.march", "mod C do end");
      ];
      let paths = Archive_store.dep_lib_paths_for_archive (Filename.concat d "a") in
      Alcotest.(check bool) "direct dep lib on path" true
        (mem_canon (Filename.concat d "b/lib") paths);
      Alcotest.(check bool) "dep-of-dep lib on path" true
        (mem_canon (Filename.concat d "c/lib") paths))

let test_dep_lib_paths_cycle_terminates () =
  with_temp_dir (fun d ->
      make_package d [
        ("a/forge.toml", "[package]\nname = \"a\"\n\n[deps]\nb = { path = \"../b\" }\n");
        ("a/lib/a.march", "mod A do end");
        ("b/forge.toml", "[package]\nname = \"b\"\n\n[deps]\na = { path = \"../a\" }\n");
        ("b/lib/b.march", "mod B do end");
      ];
      (* Mutual deps must terminate and not re-add the archive's own lib. *)
      let paths = Archive_store.dep_lib_paths_for_archive (Filename.concat d "a") in
      Alcotest.(check bool) "dep lib on path" true
        (mem_canon (Filename.concat d "b/lib") paths);
      Alcotest.(check bool) "archive's own lib not re-added" false
        (mem_canon (Filename.concat d "a/lib") paths))

(* ------------------------------------------------------------------ *)
(*  Suite                                                               *)
(* ------------------------------------------------------------------ *)

let () =
  Alcotest.run "forge-cas" [
    "canonical-archive", [
      Alcotest.test_case "files sorted lexicographically"  `Quick test_collect_files_sorted;
      Alcotest.test_case ".git directory excluded"         `Quick test_collect_files_skips_git;
      Alcotest.test_case "hash is deterministic"           `Quick test_hash_deterministic;
      Alcotest.test_case "different content → diff hash"   `Quick test_hash_changes_with_content;
      Alcotest.test_case "add order irrelevant (sorted)"   `Quick test_hash_stable_across_order;
      Alcotest.test_case ".git excluded from hash"         `Quick test_hash_ignores_git_dir;
      Alcotest.test_case "a dangling link hides no file"   `Quick test_dangling_link_hides_nothing;
      Alcotest.test_case "AppleDouble ._* not collected"   `Quick test_appledouble_not_collected;
      Alcotest.test_case "AppleDouble ._* not hashed"      `Quick test_appledouble_hash_equals_clean;
      Alcotest.test_case "._ only as a name prefix"        `Quick test_appledouble_only_prefix;
      Alcotest.test_case "legacy hash counts ._*"          `Quick test_appledouble_legacy_hash;
    ];
    "cas-store", [
      Alcotest.test_case "store and lookup"                `Quick test_store_and_lookup;
      Alcotest.test_case "store is idempotent"             `Quick test_store_idempotent;
      Alcotest.test_case "verify intact archive"           `Quick test_verify_intact;
      Alcotest.test_case "verify detects tampering"        `Quick test_verify_detects_tampering;
    ];
    "archive-lib-paths", [
      Alcotest.test_case "config/ + .forge/generated included" `Quick test_lib_paths_include_config_and_generated;
      Alcotest.test_case "missing dirs omitted"                `Quick test_lib_paths_omit_missing_dirs;
      Alcotest.test_case "dep lib paths are transitive"        `Quick test_dep_lib_paths_transitive;
      Alcotest.test_case "dep cycles terminate"                `Quick test_dep_lib_paths_cycle_terminates;
    ];
  ]
