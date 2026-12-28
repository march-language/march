(** `forge impact NAME`: what another version of a dependency would change for
    this project, before it is installed.

    {v
    forge impact NAME [--all]     the newest release (a registry dependency),
                                  or the branch's head (a git branch one)
    forge impact NAME --to V      release V; for a git dependency, a tag,
                                  branch or commit
    forge impact NAME --path DIR  a copy on disk
    v}

    The project is typechecked twice, with the installed version and with the
    other one in its place on the library path; no file of the project and no
    installed package changes.  Both runs are [march facts --api
    --diagnostics] (lib/driver/api_facts.ml); the comparison and the report
    are Datalog rules in forge/march/impact.march. *)

let ( let* ) = Result.bind

let version_of dir =
  match Project.load_from_dir dir with
  | Ok p -> Some p.Project.version
  | Error _ -> None

let run_quiet cmd = Sys.command (cmd ^ " >/dev/null 2>&1")

(* A clone of its own: the installed copies are keyed by commit and belong to
   the lockfile. *)
let clone ~name ~url ~reference ~scratch =
  if reference = "" || reference.[0] = '-' then Error (Printf.sprintf "`%s` is not a git reference" reference)
  else
    let dest = Filename.concat scratch name in
    let git args = Printf.sprintf "git -c advice.detachedHead=false %s" args in
    match
      Net_gate.permit ~what:(Printf.sprintf "fetch `%s` from %s" name url)
        ~remedy:"`--path DIR` compares with a copy on disk."
    with
    | Error e -> Error e
    | Ok () ->
      if run_quiet (git (Printf.sprintf "clone %s %s" (Filename.quote url) (Filename.quote dest))) <> 0 then
        Error (Printf.sprintf "could not clone %s" url)
      else
        (* A branch exists in the clone as origin/NAME; try that first, so the
           head is meant and not a local copy of the default branch. *)
        let checkout r = run_quiet (git (Printf.sprintf "-C %s checkout --detach %s" (Filename.quote dest) (Filename.quote r))) = 0 in
        if checkout ("origin/" ^ reference) || checkout reference then Ok dest
        else Error (Printf.sprintf "%s has no tag, branch or commit `%s`" url reference)

let release ~name ~wanted ~installed ~scratch =
  let* () =
    Net_gate.permit ~what:(Printf.sprintf "fetch another release of `%s`" name)
      ~remedy:"`--path DIR` compares with a copy on disk."
  in
  let registry = Registry_query.registry_base_url () in
  let* binary = Registry_query.compile_client () in
  let* versions = Registry_query.available_versions ~binary ~registry name in
  let* version =
    match wanted with
    | Some v -> Ok v
    | None ->
      match Cmd_outdated.pick_latest versions with
      | None -> Error (Printf.sprintf "the registry lists no release of `%s`" name)
      | Some v when Some v = installed ->
        Error (Printf.sprintf "%s %s is the newest release and is installed; name another with --to" name v)
      | Some v -> Ok v
  in
  Cmd_outdated.fetch_release ~binary ~registry ~scratch ~name ~version versions
  |> Result.map_error (Printf.sprintf "%s %s: %s" name version)

(* The other version's directory. *)
let other_version ~root ~name ~(dep : Project.dep) ~installed ~path ~wanted ~scratch =
  match path, wanted, dep with
  | Some _, Some _, _ -> Error "--path and --to both name the version; give one"
  | Some dir, None, _ ->
    if Sys.file_exists dir && Sys.is_directory dir then Ok (Unix.realpath dir)
    else Error (Printf.sprintf "no directory %s" dir)
  | None, _, Project.RegistryDep _ -> release ~name ~wanted ~installed ~scratch
  | None, _, (Project.GitTagDep { url; _ } | Project.GitBranchDep { url; _ } | Project.GitRevDep { url; _ }) ->
    let* reference =
      match wanted, dep with
      | Some r, _ -> Ok r
      | None, Project.GitBranchDep { branch; _ } -> Ok branch
      | None, _ -> Error (Printf.sprintf "`%s` is pinned in git: name the version to compare with, --to TAG" name)
    in
    (* A git url in forge.toml may be a path relative to the project. *)
    let local = if Filename.is_relative url && Sys.file_exists (Filename.concat root url) then Filename.concat root url else url in
    clone ~name ~url:local ~reference ~scratch
  | None, _, Project.PathDep _ ->
    Error (Printf.sprintf "`%s` is a path dependency: name the other copy, --path DIR" name)

let march_files dir =
  let lib = Filename.concat dir "lib" in
  Cmd_build.find_march_files (if Sys.file_exists lib then lib else dir)

let inside dir file =
  let real f = try Unix.realpath f with _ -> f in
  String.starts_with ~prefix:(real dir ^ "/") (real file)

(* The facts of the project with [name] taken from [dir]. *)
let facts ~proj ~name ~dir ?swap () : (string, string) result =
  let* files = Cmd_facts.project_files proj in
  let env = Cmd_build.lib_path_env ~grants:false ?swap proj in
  let rc, out, err =
    Cmd_build.run_capture
      (Printf.sprintf "%smarch facts --api --diagnostics %s" env
         (String.concat " " (List.map Filename.quote (files @ march_files dir))))
  in
  if rc <> 0 then Error (if String.trim err = "" then Printf.sprintf "march facts exited %d" rc else String.trim err)
  else
    match List.filter (fun l -> l <> "") (String.split_on_char '\n' out) with
    | schema :: rows when String.starts_with ~prefix:"schema\t" schema ->
      let owners =
        List.filter_map (fun l ->
            match Cmd_facts.fields_of l with
            | [ "module"; m; file ] ->
              if inside dir file then Some (Cmd_facts.line [ "module_pkg"; m; name ])
              else if List.exists (fun f -> f = file) files then
                Some (Cmd_facts.line [ "module_pkg"; m; proj.Project.name ])
              else None
            | _ -> None) rows
      in
      Ok (String.concat "\n" ((schema :: rows) @ owners) ^ "\n")
    | _ -> Error "march facts printed no schema line. The project's compiler may predate `forge impact`."

(* Packages [dir] declares, itself or through others, that are not installed. *)
let missing ~proj ~swap =
  let coords = Project.dep_coords ~project_root:proj.Project.root in
  Cmd_build.collect_transitive_deps ~coords ~swap (Hashtbl.create 16)
    (proj.Project.root, Cmd_build.build_scope ~release:false proj)
  |> List.filter_map (fun (root, name, dep) ->
      match Cmd_build.installed_dep_root ~coords ~root (name, dep) with
      | Some d when Sys.file_exists d -> None
      | _ -> Some name)

let compare_versions ~all ~proj ~name ~installed_dir ~dir ~label : (int, string) result =
  let* () =
    match Project.load_from_dir dir with
    | Ok p when p.Project.name <> name ->
      Error (Printf.sprintf "%s holds the package `%s`, not `%s`" dir p.Project.name name)
    | Ok _ -> Ok ()
    | Error e -> Error e
  in
  let show d = Option.value ~default:"?" (version_of d) in
  let was = show installed_dir and now = show dir in
  let now = match label with Some l when now = was || now = "?" -> Printf.sprintf "%s (%s)" now l | _ -> now in
  let* before = facts ~proj ~name ~dir:installed_dir () in
  let* after =
    facts ~proj ~name ~dir ~swap:(name, dir) ()
    |> Result.map_error (fun e ->
        let need = match missing ~proj ~swap:(name, dir) with
          | [] -> ""
          | ps -> Printf.sprintf "\nIt needs %s, which this project does not have installed." (String.concat ", " ps) in
        Printf.sprintf "the project does not load with %s %s:\n%s%s" name now e need)
  in
  (match missing ~proj ~swap:(name, dir) with
   | [] -> ()
   | ps ->
     Printf.eprintf "note: %s %s needs %s, which this project does not have installed\n%!" name now (String.concat ", " ps));
  let write text =
    let f = Filename.temp_file "forge-impact" ".facts" in
    Out_channel.with_open_bin f (fun oc -> output_string oc text);
    f
  in
  let a = write before in
  let b = write after in
  Fun.protect ~finally:(fun () -> List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ a; b ])
    (fun () ->
       Cmd_facts.run_program
         ([ "impact" ] @ (if all then [ "--all" ] else [])
          @ [ name; was; now; proj.Project.name; proj.Project.root; a; b ]))

(** `forge impact`.  Returns the exit code: 1 when the project would stop
    compiling. *)
let run ?(all = false) ?path ?wanted ~(name : string) () : (int, string) result =
  let path = Option.map (fun p -> if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p) path in
  let* proj = Project.load () in
  let root = proj.Project.root in
  let scope = Cmd_build.build_scope ~release:false proj in
  let* () = Cmd_build.deps_preflight ~scope proj in
  let coords = Project.dep_coords ~project_root:root in
  let entries = Cmd_build.collect_transitive_deps ~coords (Hashtbl.create 16) (root, scope) in
  match List.find_opt (fun (_, n, _) -> n = name) entries with
  | None -> Error (Printf.sprintf "`%s` is not a dependency of this project" name)
  | Some (from, _, dep) ->
    match Cmd_build.installed_dep_root ~coords ~root:from (name, dep) with
    | None -> Error (Printf.sprintf "`%s` is not installed; run `forge deps`" name)
    | Some installed_dir ->
      let scratch = Filename.temp_dir "forge-impact" "" in
      Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote scratch)))
        (fun () ->
           let* dir =
             other_version ~root ~name ~dep ~installed:(version_of installed_dir) ~path ~wanted ~scratch in
           let label = match wanted, path, dep with
             | Some r, _, _ -> Some r
             | _, Some p, _ -> Some p
             | _, _, Project.GitBranchDep { branch; _ } -> Some branch
             | _ -> None in
           compare_versions ~all ~proj ~name ~installed_dir ~dir ~label)
