(** forge facts: the project as facts, and Datalog rules over them.

    {v
    forge facts [--obligations]               print the facts
    forge facts --rules FILE GOAL [--explain] run Datalog rules over them
    forge check                               also runs the rules in rules.dl
    forge facts --why-cap CAP [--from FN] [--all] [--explain]
                                              which functions FN reaches need CAP, and how
    forge facts --actors                      actors that may wait for each other, and
                                              messages and actors nothing uses
    v}

    The March program does all of it when there is one
    (forge/march/project_facts.march). What is here collects the facts for
    `forge impact` and `forge audit --paths`, and prints them without the program.

    The facts are [march facts] on the files [forge check] checks, with the
    project's library path, plus what only forge knows:

    {v
    pkg P             the project, or a dependency it installs
    depends P Q       P's forge.toml lists Q
    module_pkg M P    module M is declared in a file of package P
    v}

    [lib/typecheck/typecheck_facts.ml] documents the compiler's relations.
    The rules run in the forge-march program ([forge/march/cmd_facts.march])
    on the March Datalog engine; forge writes the facts to a temporary file
    and hands it over, as [forge audit --why] does. *)

(* The escapes of [Typecheck_facts.field]; [forge audit --why] writes the same. *)
let line fields = String.concat "\t" (List.map Cmd_audit.facts_field fields)

(** The files [forge check] checks: lib/, and the entry of an app or tool. *)
let project_files (proj : Project.project) : (string list, string) result =
  let lib_dir = Filename.concat proj.Project.root "lib" in
  let files = Cmd_build.find_march_files lib_dir in
  match proj.Project.project_type with
  | Project.Lib ->
    if files = [] then Error (Printf.sprintf "no .march files found in %s" lib_dir) else Ok files
  | Project.App | Project.Tool ->
    match Project.entry proj with
    | Error e -> Error e
    | Ok entry ->
      let real f = try Unix.realpath f with _ -> f in
      (* The entry first: its module is the one `march facts` calls the entry. *)
      Ok (entry :: List.filter (fun f -> real f <> real entry) files)

(** Each installed package of the project's build: its name and root
    directory, the project first. *)
let packages (proj : Project.project) : (string * string) list =
  let coords = Project.dep_coords ~project_root:proj.Project.root in
  let entries =
    Cmd_build.collect_transitive_deps ~coords (Hashtbl.create 16)
      (proj.Project.root, Cmd_build.build_scope ~release:false proj)
  in
  (proj.Project.name, proj.Project.root)
  :: List.filter_map
       (fun (root, name, dep) ->
          match Cmd_build.installed_dep_root ~coords ~root (name, dep) with
          | Some dir when Sys.file_exists dir -> Some (name, dir)
          | _ -> None)
       entries

(** [pkg], [depends] and [module_pkg] lines.  [module_files] is each user
    module with the file that declares it, read back from the compiler's
    [module] facts. *)
let package_lines (proj : Project.project) ~(module_files : (string * string) list) : string list =
  let pkgs = packages proj in
  let known name = List.mem_assoc name pkgs in
  let deps_of (name, dir) =
    if dir = proj.Project.root then List.map fst (Cmd_build.build_scope ~release:false proj)
    else
      match Project.load_from_dir dir with
      | Ok p -> List.map fst p.Project.deps
      | Error _ -> ignore name; []
  in
  let real f = try Unix.realpath f with _ -> f in
  (* The package whose root is the longest prefix of the file: a path
     dependency may sit inside the project's own directory. *)
  let owner file =
    let file = real file in
    List.fold_left
      (fun best (name, dir) ->
         let dir = real dir in
         let pre = if dir <> "" && dir.[String.length dir - 1] = '/' then dir else dir ^ "/" in
         let n = String.length pre in
         if String.length file >= n && String.sub file 0 n = pre then
           match best with
           | Some (_, m) when m >= n -> best
           | _ -> Some (name, n)
         else best)
      None pkgs
    |> Option.map fst
  in
  List.map (fun (name, _) -> line [ "pkg"; name ]) pkgs
  @ List.concat_map
      (fun ((name, _) as p) ->
         List.filter_map (fun d -> if known d then Some (line [ "depends"; name; d ]) else None) (deps_of p))
      pkgs
  @ List.filter_map
      (fun (m, file) -> Option.map (fun p -> line [ "module_pkg"; m; p ]) (owner file))
      module_files

(** A fact line's fields, unescaped. *)
let fields_of (l : string) : string list =
  let unescape s =
    let b = Buffer.create (String.length s) in
    let n = String.length s in
    let rec go i =
      if i < n then
        if s.[i] = '\\' && i + 1 < n then begin
          Buffer.add_char b (match s.[i + 1] with 't' -> '\t' | 'n' -> '\n' | c -> c);
          go (i + 2)
        end else begin
          Buffer.add_char b s.[i];
          go (i + 1)
        end
    in
    go 0;
    Buffer.contents b
  in
  List.map unescape (String.split_on_char '\t' l)

(** The project's facts as text: the schema line, then every fact sorted. *)
let collect ?(obligations = false) ?(grants = true) () : (string, string) result =
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    match project_files proj with
    | Error e -> Error e
    | Ok files ->
      match Cmd_build.deps_preflight ~scope:(Cmd_build.build_scope ~release:false proj) proj with
      | Error e -> Error e
      | Ok () ->
        let lib_path_env = Cmd_build.lib_path_env ~grants proj in
        let rc, out, err =
          Cmd_build.run_capture
            (Printf.sprintf "%smarch facts %s%s" lib_path_env
               (if obligations then "--obligations " else "")
               (String.concat " " (List.map Filename.quote files)))
        in
        if rc <> 0 then
          Error
            (Printf.sprintf "march facts exited %d%s" rc
               (if String.trim err = "" then "" else "\n" ^ String.trim err))
        else
          match List.filter (fun l -> l <> "") (String.split_on_char '\n' out) with
          | schema :: facts when String.length schema > 7 && String.sub schema 0 7 = "schema\t" ->
            let module_files =
              List.filter_map
                (fun l -> match fields_of l with [ "module"; m; file ] -> Some (m, file) | _ -> None)
                facts
            in
            let all = List.sort_uniq String.compare (facts @ package_lines proj ~module_files) in
            Ok (String.concat "\n" (schema :: all) ^ "\n")
          | _ ->
            Error
              "march facts printed no schema line. The project's compiler may predate `march facts`."

(* `forge facts ARGS` in the March program, which checks the dependencies and
   collects the facts itself; [here] without the program. *)
let through_program (args : string list) (here : unit -> (int, string) result) : (int, string) result =
  match March_program.run_checked (March_program.Unchecked { quiet = false }) ("facts" :: args) with
  | Some status -> Ok status
  | None -> here ()

(** `forge facts`. Returns the exit code. *)
let print ?(obligations = false) () : (int, string) result =
  through_program (if obligations then [ "--obligations" ] else []) (fun () ->
      Result.map (fun text -> print_string text; 0) (collect ~obligations ()))

(* Do these rules read [obligation]?  Its facts cost a z3 run, so they are
   collected on demand, and rules that read them without having them would find
   nothing and look satisfied.  Any mention counts, a comment's too: a run too
   many is only slower. *)
let mentions_obligation (text : string) : bool =
  let w = "obligation" in
  let n = String.length w in
  let rec at i = i + n <= String.length text && (String.sub text i n = w || at (i + 1)) in
  at 0

let reads_obligations ?(goal = "") (rules : string) : bool =
  mentions_obligation goal
  || (match In_channel.with_open_bin rules In_channel.input_all with
      | text -> mentions_obligation text
      | exception Sys_error _ -> false)

let with_facts_file ?(obligations = false) ?(grants = true) (k : string -> (int, string) result) : (int, string) result =
  match collect ~obligations ~grants () with
  | Error e -> Error e
  | Ok text ->
    let file = Filename.temp_file "forge-facts" ".facts" in
    Fun.protect ~finally:(fun () -> try Sys.remove file with Sys_error _ -> ())
      (fun () ->
         Out_channel.with_open_bin file (fun oc -> output_string oc text);
         k file)

let run_program (args : string list) : (int, string) result =
  match March_program.run args with
  | Some status -> Ok status
  | None ->
    Error
      "this runs in the forge-march program, which was not found next to forge (or FORGE_MARCH_BIN is \
       `off`). Set FORGE_MARCH_BIN to its path. `forge facts` alone prints the facts without it."

(** `forge facts --rules FILE GOAL`.  Returns the exit code. *)
let query ?(explain = false) ~(rules : string) ~(goal : string) () : (int, string) result =
  if not (Sys.file_exists rules) then Error (Printf.sprintf "no rules file %s" rules)
  else
    (* Before the project is left for the temporary file's directory. *)
    let rules = try Unix.realpath rules with _ -> rules in
    let explain = if explain then [ "--explain" ] else [] in
    through_program (explain @ [ "--rules"; rules; "--"; goal ]) (fun () ->
        with_facts_file ~obligations:(reads_obligations ~goal rules) (fun file ->
            run_program ([ "facts-query" ] @ explain @ [ file; rules; goal ])))

(** `forge facts --why-cap CAP`.  Returns the exit code. *)
let why_cap ?(explain = false) ?(all = false) ?from ~(cap : string) () : (int, string) result =
  match Cmd_audit.why_capability ~flag:"--why-cap" cap with
  | Error e -> Error e
  | Ok asked ->
    let options =
      (if explain then [ "--explain" ] else []) @ (if all then [ "--all" ] else [])
      @ (match from with Some f -> [ "--from"; f ] | None -> []) in
    through_program (options @ [ "--why-cap"; asked ]) (fun () ->
        with_facts_file (fun file -> run_program ([ "facts-why" ] @ options @ [ file; asked ])))

(** `forge facts --actors`.  Returns the exit code. *)
let actors () : (int, string) result =
  through_program [ "--actors" ] (fun () -> with_facts_file (fun file -> run_program [ "facts-actors"; file ]))

(** The project rules [forge check] runs, when the project has them. *)
let rules_file (proj : Project.project) : string option =
  let f = Filename.concat proj.Project.root "rules.dl" in
  if Sys.file_exists f then Some f else None

(** Run the project rules.  [Error] when one is broken, when they cannot be
    read, and when the program that runs them is missing: a rule that was not
    checked must not look like one that holds. *)
let check_rules (rules : string) : (unit, string) result =
  match with_facts_file ~obligations:(reads_obligations rules) (fun file -> run_program [ "facts-check"; file; rules ]) with
  | Ok 0 -> Ok ()
  | Ok _ -> Error (Printf.sprintf "project rules failed (%s)" rules)
  | Error e -> Error (Printf.sprintf "project rules not checked (%s): %s" rules e)
