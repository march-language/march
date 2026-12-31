(** forge search [QUERY] [--type TYPE] [--doc KEYWORDS] [--law TEXT] [--callers NAME] [--limit N] [--json]

    Hoogle-style search across March stdlib and project dependencies.
    Searches function names, type signatures, doc strings, and the theorems
    of `@[lemma]`s (a name search also finds the lemmas whose theorem calls
    that name).

    This finds the directories; [March_search.Search_cli] does the rest. *)

module Search_cli = March_search.Search_cli

let index_cache_path root =
  Filename.concat root (Filename.concat ".march" "search-index.json")

(** All source directories of the project's dependencies, each at the version
    forge.lock names. *)
let dep_source_dirs ~root (deps : (string * Project.dep) list) =
  let coords = Project.dep_coords ~project_root:root in
  List.concat_map (Cmd_build.dep_to_lib_paths ~coords ~root) deps

let run_here (q : Search_cli.query) ~rebuild =
  let root, deps = match Project.load () with
    | Ok p -> (p.Project.root, p.Project.deps @ p.Project.dev_deps @ p.Project.dev_only_deps @ p.Project.test_deps)
    | Error _ -> (Filename.current_dir_name, [])
  in
  match Search_cli.run ~dirs:(dep_source_dirs ~root deps) ~cache:(index_cache_path root) ~rebuild q with
  | Ok () -> ()
  | Error msg -> Printf.eprintf "error: %s\n%!" msg; exit 1

(* The March program does it when there is one (forge/march/cmd_search.march).
   It ends with 3 when the project's toolchain has no `march search`. *)
let run ~query ~type_sig ~doc_query ?(law_query = "") ~callers ~limit ~as_json ~plain ~rebuild () =
  let value name v = if v = "" then [] else [ name; v ] in
  let flag name on = if on then [ name ] else [] in
  match
    March_program.run
      ([ "search"; "--limit"; string_of_int limit ] @ value "--name" query @ value "--type" type_sig @ value "--doc" doc_query
       @ value "--law" law_query @ value "--callers" callers @ flag "--json" as_json @ flag "--plain" plain @ flag "--rebuild" rebuild)
  with
  | Some 0 -> ()
  | None | Some 3 ->
    run_here ~rebuild { Search_cli.name = query; type_sig; doc = doc_query; law = law_query; callers; limit; as_json; plain }
  | Some status -> exit status
