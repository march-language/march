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
    [Ok None] when the project has none. *)
let project_rules (proj : Project.project) : (string option, string) result =
  match Cmd_facts.rules_file proj with
  | None -> Ok None
  | Some rules -> Result.map (fun () -> Some "project rules hold") (Cmd_facts.check_rules rules)

(** [forge check] through the March program: [Some status], or [None] when
    there is no program. *)
let through_program () : int option =
  March_program.run_checked (March_program.Unchecked { quiet = false }) [ "check" ]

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
