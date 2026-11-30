(* forge notebook serve: which project a notebook runs in, and what its
   cells can load (Cmd_notebook). *)

open March_forge

let rec rm_rf path =
  if Sys.is_directory path then begin
    Array.iter (fun f -> rm_rf (Filename.concat path f)) (Sys.readdir path);
    Sys.rmdir path
  end else Sys.remove path

let with_tmp f =
  let dir = Filename.temp_dir "forge_notebook_" "" in
  Fun.protect ~finally:(fun () -> rm_rf dir) (fun () -> f dir)

let write path content =
  let oc = open_out path in
  output_string oc content;
  close_out oc

let mkdir_p path = ignore (Sys.command ("mkdir -p " ^ Filename.quote path))

let lib_toml name =
  Printf.sprintf "[package]\nname = %S\nversion = \"0.1.0\"\ntype = \"lib\"\n\n[deps]\n" name

(* A project with a notebook two levels down, as march_ml keeps
   examples/scroll/*.scrollmd. *)
let make_project root =
  write (Filename.concat root "forge.toml") (lib_toml "analysis");
  mkdir_p (Filename.concat root "lib");
  write (Filename.concat root "lib/analysis.march") "mod Analysis do\n  fn one() do 1 end\nend\n";
  let nb_dir = Filename.concat root "examples/notebooks" in
  mkdir_p nb_dir;
  Filename.concat nb_dir "report.scrollmd"

let test_finds_enclosing_project () =
  with_tmp (fun root ->
    let nb = make_project root in
    match Cmd_notebook.find_project_root (Filename.dirname nb) with
    | Some dir ->
      Alcotest.(check string) "the nearest forge.toml above the notebook"
        (Unix.realpath root) (Unix.realpath dir)
    | None -> Alcotest.fail "no project found")

let test_no_project () =
  with_tmp (fun root ->
    (* A directory with no forge.toml at or above it (temp dirs live under
       /var or /tmp, which have none). *)
    let dir = Filename.concat root "loose" in
    mkdir_p dir;
    Alcotest.(check bool) "no project" true
      (Cmd_notebook.find_project_root dir = None))

let test_env_has_project_lib () =
  with_tmp (fun root ->
    let nb = make_project root in
    match Cmd_notebook.notebook_project nb with
    | None -> Alcotest.fail "notebook project did not load"
    | Some proj ->
      let env = Cmd_notebook.notebook_env_of_project proj in
      Alcotest.(check string) "cells run from the project root"
        (Unix.realpath root) (Unix.realpath env.Cmd_notebook.root);
      let lib = Unix.realpath (Filename.concat root "lib") in
      Alcotest.(check bool) "the project's lib/ is on the cells' path" true
        (List.exists (fun p -> try Unix.realpath p = lib with Unix.Unix_error _ -> false)
           env.Cmd_notebook.lib_paths);
      Alcotest.(check bool) "no grants without a granted dep" true
        (env.Cmd_notebook.grants_file = None);
      Alcotest.(check string) "no native code without [[ffi]]" ""
        (String.trim env.Cmd_notebook.repl_args))

let test_path_dep_on_cells_path () =
  with_tmp (fun root ->
    let dep = Filename.concat root "helpers" in
    mkdir_p (Filename.concat dep "lib");
    write (Filename.concat dep "forge.toml") (lib_toml "helpers");
    write (Filename.concat dep "lib/helpers.march") "mod Helpers do\n  fn two() do 2 end\nend\n";
    let app = Filename.concat root "app" in
    mkdir_p app;
    let nb = make_project app in
    write (Filename.concat app "forge.toml")
      (lib_toml "analysis" ^ "helpers = { path = \"../helpers\" }\n");
    match Cmd_notebook.notebook_project nb with
    | None -> Alcotest.fail "notebook project did not load"
    | Some proj ->
      let env = Cmd_notebook.notebook_env_of_project proj in
      let dep_lib = Unix.realpath (Filename.concat dep "lib") in
      Alcotest.(check bool) "a path dependency's lib/ is on the cells' path" true
        (List.exists (fun p -> try Unix.realpath p = dep_lib with Unix.Unix_error _ -> false)
           env.Cmd_notebook.lib_paths))

let () =
  Alcotest.run "forge notebook" [
    "project", [
      Alcotest.test_case "finds the enclosing project" `Quick test_finds_enclosing_project;
      Alcotest.test_case "no project above a loose notebook" `Quick test_no_project;
      Alcotest.test_case "cells see the project's lib/" `Quick test_env_has_project_lib;
      Alcotest.test_case "cells see path dependencies" `Quick test_path_dep_on_cells_path;
    ];
  ]
