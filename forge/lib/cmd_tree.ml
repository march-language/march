(** forge tree / forge why — show the dependency graph.

    forge.lock stores a flat list of resolved packages with no edges, so the
    graph is reconstructed by reading each installed dependency's own
    forge.toml. Git/registry deps live under ~/.march/cas/deps/<name>;
    path deps are relative to the forge.toml that declares them. Dependencies
    that aren't installed (or can't be read) show as leaves. *)

(* Git/registry deps are installed under [~/.march/cas/deps/<name>] (see
   [Project.dep_root_dir]) — NOT under the project root. [base] is the
   directory of the project that DECLARED [dep], needed to resolve a
   relative PathDep. [coords] is what the forge.lock of the project the
   command runs in names ([Project.dep_coords]): the cache holds every version
   any project uses. *)
let dep_dir ?coords ~base ~name ~dep () =
  match Project.dep_root_dir ?coords ~project_root:base (name, dep) with
  | Some d -> d
  | None -> Filename.concat base name

(* Walk the installed dependency dirs from [proj], building a name -> child
   names adjacency table. Returns (root_name, deps_of). *)
let build_adjacency proj =
  let root = proj.Project.root in
  let coords = Project.dep_coords ~project_root:root in
  let tbl = Hashtbl.create 32 in
  let rec visit ~base ~name ~dep_opt =
    if not (Hashtbl.mem tbl name) then begin
      let dir = match dep_opt with
        | None     -> root
        | Some dep -> dep_dir ~coords ~base ~name ~dep ()
      in
      let deps =
        match Project.load_from_dir dir with
        | Ok p    -> p.Project.deps
        | Error _ -> []
      in
      Hashtbl.replace tbl name (List.map fst deps);
      List.iter (fun (cname, cdep) -> visit ~base:dir ~name:cname ~dep_opt:(Some cdep)) deps
    end
  in
  visit ~base:root ~name:proj.Project.name ~dep_opt:None;
  (proj.Project.name, fun name -> Option.value ~default:[] (Hashtbl.find_opt tbl name))

(* `forge tree --cycles` and `forge why --explain` are Datalog queries, and the
   Datalog engine is a March module (stdlib/datalog.march).  Only the March
   program (forge/march/, run by March_program) answers them; this OCaml code
   is the fallback for the plain forms. *)
let needs_march what =
  Printf.sprintf
    "`forge %s` runs in the forge-march program, which was not found next to forge (or FORGE_MARCH_BIN is `off`). Set \
     FORGE_MARCH_BIN to its path."
    what

(* `forge tree --cycles` lists the packages that depend on themselves through
   some chain; the tree alone only marks where a walk met one again. *)
let run_tree ?(cycles = false) () =
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    let (root, deps_of) = build_adjacency proj in
    if cycles then Error (needs_march "tree --cycles")
    else begin
      List.iter print_endline (Deptree.render_tree ~root ~deps_of);
      Ok ()
    end

(* `forge why --explain` prints one proof that the root reaches the package:
   each line is a fact, indented under the fact it supports, with the rule
   that derived it. *)
let run_why ?(explain = false) name =
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    let (root, deps_of) = build_adjacency proj in
    if explain then Error (needs_march "why --explain")
    else begin
      (match Deptree.why ~root ~deps_of ~target:name with
       | [] -> Printf.printf "%s is not a dependency of %s\n" name root
       | paths -> List.iter (fun path -> print_endline (String.concat " -> " path)) paths);
      Ok ()
    end
