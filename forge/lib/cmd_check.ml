(** forge check

    Typecheck every .march file under lib/ via [march --check], plus the
    entry point for app/tool projects.  Emits no binary and skips island
    WASM generation.  Returns a non-zero exit status if any file fails.

    A project with a [rules.dl] at its root also has its rules run over the
    facts of [forge facts]: every relation named [violation] or
    [violation_...] must come out empty ([Cmd_facts.check_rules]).

    This is the fast feedback command for editor / pre-commit use: it
    catches orphan modules that have bit-rotted without paying for codegen
    or linking.  [forge build] also runs the same checks, but additionally
    produces the binary and island sidecars. *)

(** The first part of a check: load the project, find its files and its
    entry, and run the dependency preflight.  [Ok] carries what the second
    part needs. *)
let prepare () =
  match Project.load () with
  | Error msg -> Error msg
  | Ok proj ->
    let lib_dir = Filename.concat proj.Project.root "lib" in
    let files   = Cmd_build.find_march_files lib_dir in
    let entry =
      match proj.Project.project_type with
      | Project.Lib -> None
      | Project.App | Project.Tool -> Some (Project.entry proj)
    in
    if files = [] && not (match entry with Some (Ok _) -> true | _ -> false) then
      Error (Printf.sprintf "no .march files found in %s" lib_dir)
    else begin
      match Cmd_build.deps_preflight
              ~scope:(Cmd_build.build_scope ~release:false proj) proj with
      | Error e -> Error e
      | Ok () -> Ok (proj, lib_dir, files, entry)
    end

(** The last part of a check that passed so far: the project's own rules.
    [Ok None] when the project has none.  [forge check] runs this also after
    the March program has done the typechecking (forge/bin/main.ml), because
    the facts the rules read are still collected in OCaml. *)
let project_rules (proj : Project.project) : (string option, string) result =
  match Cmd_facts.rules_file proj with
  | None -> Ok None
  | Some rules -> Result.map (fun () -> Some "project rules hold") (Cmd_facts.check_rules rules)

(** Does the project have rules of its own?  Found without reading the
    manifest, so nothing is printed. *)
let has_rules () =
  match Project.find_forge_toml () with
  | Some root -> Sys.file_exists (Filename.concat root "rules.dl")
  | None -> false

(** [forge check] through the March program: [Some status], or [None] when
    there is no program.

    The program compares the dependencies with forge.lock itself.  It exits 3
    when one of them has to be downloaded, which takes the registry client:
    then the preflight runs here and the program again, told that it is done.
    A project with rules takes that second way from the start, because the
    facts the rules read are collected in OCaml and need the project loaded. *)
let through_program () : int option =
  let prepared () =
    match prepare () with
    | Error m -> Printf.eprintf "error: %s\n%!" m; Some 1
    | Ok (proj, _, _, _) ->
      match March_program.run [ "check"; "--deps-checked" ] with
      | Some 0 ->
        (match project_rules proj with
         | Ok None -> Some 0
         | Ok (Some held) -> Printf.printf "%s\n%!" held; Some 0
         | Error m -> Printf.eprintf "error: %s\n%!" m; Some 1)
      | other -> other
  in
  if March_program.locate () = None then None
  else if has_rules () then prepared ()
  else begin
    let file = Filename.temp_file "forge_warned" ".txt" in
    let status = March_program.run [ "check"; "--hand-back"; file ] in
    let printed = try In_channel.with_open_bin file In_channel.input_all with Sys_error _ -> "" in
    (try Sys.remove file with Sys_error _ -> ());
    match status with
    | Some 3 -> Project.mark_warned printed; prepared ()
    | other -> other
  end

let check ?(_quiet = false) () =
  let t0 = Unix.gettimeofday () in
  match prepare () with
  | Error msg -> Error msg
  | Ok (proj, lib_dir, files, entry) ->
      let lib_path_env = Cmd_build.lib_path_env proj in
      (* For app/tool: include the entry even if it lives outside lib/.
         For lib: files already covers everything. *)
      match (match entry with Some (Error e) -> Error e | _ -> Ok ()) with
      | Error e -> Error e
      | Ok () ->
      let all_files =
        match entry with
        | None | Some (Error _) -> files
        | Some (Ok entry_path) ->
          (* Avoid duplicate-checking the entry if it already lives under lib/. *)
          let entry_abs = try Unix.realpath entry_path with _ -> entry_path in
          let already_included = List.exists (fun f ->
            let a = try Unix.realpath f with _ -> f in
            a = entry_abs
          ) files in
          if already_included then files else entry_path :: files
      in
      let cache_dir = Filename.concat proj.Project.root (Filename.concat ".forge" "check-cache") in
      let library = proj.Project.project_type = Project.Lib in
      let (failed, errors, warnings) = Cmd_build.check_all ~library ~lib_path_env ~cache_dir all_files in
      Cmd_build.print_build_summary ~t0 ~errors ~warnings;
      if failed > 0 then
        Error "typecheck failed"
      else
        let ok = Printf.sprintf "checked %d file(s) in %s" (List.length all_files) lib_dir in
        match project_rules proj with
        | Ok None -> Ok ok
        | Ok (Some held) -> Ok (ok ^ "\n" ^ held)
        (* The files did pass: say so, as the March program has by now. *)
        | Error e -> Printf.printf "%s\n%!" ok; Error e
