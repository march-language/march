(** forge build [--release]

    Build behavior depends on [forge.toml]'s [package.type]:

    - [app]: compile the entry point to a native binary.  Every other .march
      file under lib/ is additionally typechecked via [march --check] so
      orphan modules cannot silently rot.

    - [lib]: typecheck every .march file under lib/ via [march --check].
      No binary is produced — a library has no single entry, and consumers
      may import any module.

    - [tool]: same as [app].

    In all cases [build_islands] then walks @island modules and emits their
    WASM sidecars. *)

(** Returns true for files that match test-file naming conventions.
    forge build (production binary) must never include these even if they
    somehow end up under lib/. *)
let is_test_file name =
  (String.length name > 5 && String.sub name 0 5 = "test_"
   && Filename.check_suffix name ".march")
  || Filename.check_suffix name "_test.march"

(* [Sys.is_directory] raises on a name that is not there, and a link whose
   target is gone is such a name: `forge build` then ended with an uncaught
   [Sys_error] for one dangling link under lib/.  Such an entry is not a
   directory. *)
let is_dir path = try Sys.is_directory path with Sys_error _ -> false

let find_march_files dir =
  (* [March_fswalk]: a link back to a directory on the current path
     (`sub -> .`) is not entered again, or two such links make the walk
     double at every level and never return. *)
  let rec walk ancestors acc d =
    if not (Sys.file_exists d) then acc
    else
    match (if Sys.is_directory d then March_fswalk.Fswalk.enter ancestors d
           else Some ancestors) with
    | None -> acc
    | Some ancestors ->
    begin
      (* Sort entries: raw Sys.readdir order is filesystem-dependent, which
         would make file discovery order nondeterministic across machines. *)
      let entries = Sys.readdir d in
      Array.sort compare entries;
      Array.fold_left (fun acc name ->
          let path = Filename.concat d name in
          if Resolver_cas_package.is_appledouble name then acc
          else if is_dir path then walk ancestors acc path
          else if Filename.check_suffix name ".march" && not (is_test_file name)
          then path :: acc
          else acc)
        acc entries
    end
  in
  walk March_fswalk.Fswalk.root [] dir

(** Collect [dir] plus every nested subdirectory under it.

    The module resolver searches each lib path FLATLY (it does not recurse
    into subdirectories when resolving an [import]).  To let projects group
    their lib/ modules into subfolders without rewriting every import, we
    expand a lib root into the root plus all of its descendant directories
    so each one becomes an independent entry on MARCH_LIB_PATH.

    Entries are sorted so MARCH_LIB_PATH order is deterministic across
    machines (raw [Sys.readdir] order is filesystem-dependent). *)
let collect_lib_dirs dir =
  let rec walk ancestors acc d =
    if not (Sys.file_exists d && Sys.is_directory d) then acc
    else
    match March_fswalk.Fswalk.enter ancestors d with
    | None -> acc
    | Some ancestors ->
      let acc = d :: acc in
      let entries = Sys.readdir d in
      Array.sort compare entries;
      Array.fold_left (fun acc name ->
          let path = Filename.concat d name in
          if is_dir path then walk ancestors acc path else acc)
        acc entries
  in
  List.rev (walk March_fswalk.Fswalk.root [] dir)

(** Read the full contents of a file, returning empty string on error. *)
let read_file path =
  try
    let ic = open_in path in
    let n  = in_channel_length ic in
    let s  = Bytes.create n in
    really_input ic s 0 n;
    close_in ic;
    Bytes.to_string s
  with _ -> ""

(** Return true if any line in [text] is exactly "@island" (trimmed). *)
let has_island_annotation text =
  let lines = String.split_on_char '\n' text in
  List.exists (fun line ->
    let t = String.trim line in
    t = "@island"
  ) lines

(** Extract the module name from the first "mod Name do" line that follows
    an "@island" annotation in [text].  Returns None if not found. *)
let extract_island_module_name text =
  let lines = Array.of_list (String.split_on_char '\n' text) in
  let n = Array.length lines in
  let i = ref 0 in
  let result = ref None in
  while !i < n && !result = None do
    if String.trim lines.(!i) = "@island" then begin
      (* Scan forward past blank/comment lines for the mod declaration *)
      let j = ref (!i + 1) in
      while !j < n && !result = None do
        let t = String.trim lines.(!j) in
        if String.length t > 4 && String.sub t 0 4 = "mod " then begin
          (* "mod Name do" or "mod Name" — extract the name token *)
          let rest = String.sub t 4 (String.length t - 4) in
          let name = match String.index_opt rest ' ' with
            | Some k -> String.sub rest 0 k
            | None   -> String.trim rest
          in
          if String.length name > 0 then result := Some name
        end else if t = "" || (String.length t >= 2 && String.sub t 0 2 = "--") then
          ()  (* skip blank lines and comments *)
        else
          j := n;  (* non-blank, non-comment, non-mod: stop scanning *)
        incr j
      done
    end;
    incr i
  done;
  !result

(** Discover all @island modules under [lib_dir].
    Returns a list of (module_name, source_path) pairs. *)
let find_island_modules lib_dir =
  let files = find_march_files lib_dir in
  List.filter_map (fun path ->
    let text = read_file path in
    if has_island_annotation text then
      match extract_island_module_name text with
      | Some name -> Some (name, path)
      | None      -> None
    else None
  ) files

(** Compile all discovered @island modules to WASM.
    Output goes to [islands_dir]/<Name>.wasm.
    Returns (compiled_count, total_count). *)
let build_islands ~lib_path_env ~islands_dir ~release lib_dir =
  let islands = find_island_modules lib_dir in
  if islands = [] then (0, 0)
  else begin
    Project.mkdir_p islands_dir;
    let total   = List.length islands in
    let built   = ref 0 in
    let opt_flag = if release then " --opt 2" else " --opt 0" in
    List.iter (fun (name, src) ->
      let out = Filename.concat islands_dir (name ^ ".wasm") in
      let cmd =
        Printf.sprintf "%smarch --compile --target wasm32-unknown-unknown%s -o %s %s"
          lib_path_env opt_flag (Filename.quote out) (Filename.quote src)
      in
      Printf.printf "  [island] %s -> %s\n%!" name (Filename.basename out);
      let rc = Sys.command cmd in
      if rc = 0 then incr built
      else Printf.eprintf "  [island] error compiling %s (exit %d)\n%!" src rc
    ) islands;
    (!built, total)
  end

(** Expand a single dep entry into the lib paths it contributes to MARCH_LIB_PATH.
    PathDeps are resolved relative to [root]; git deps use the CAS install path. *)
let dep_to_lib_paths ?coords ~root (dep_name, dep) =
  match dep with
  | Project.PathDep rel_path ->
    let abs_path = if Filename.is_relative rel_path
      then Filename.concat root rel_path
      else rel_path
    in
    let d = Filename.concat abs_path "lib" in
    if Sys.file_exists d then collect_lib_dirs d
    else if Sys.file_exists abs_path then collect_lib_dirs abs_path
    else []
  | Project.GitTagDep _ | Project.GitBranchDep _ | Project.GitRevDep _
  | Project.RegistryDep _ ->
    (* Git and registry deps install under ~/.march/cas/deps/<name>/<coord>;
       [coords] carries the coordinate from forge.lock. Without it the locator
       falls back (legacy flat install, or a single unambiguous version) —
       see Project.dep_cache_dir. *)
    (match Project.git_dep_lib_path ?coords dep_name with
     | Some p -> collect_lib_dirs p
     | None  -> [])

let installed_dep_root ?coords ~root ((name, dep) as entry) =
  match dep with
  | Project.PathDep _ -> Project.dep_root_dir ?coords ~project_root:root entry
  | _ -> Project.dep_cache_dir ?coords ~strict_locked:true name

(** Walk a project's dependency graph transitively: for every direct dep,
    also pull in ITS OWN prod [deps] (recursively), so e.g. a project
    depending on `bastion`, which itself depends on `depot`, gets `depot`
    on its MARCH_LIB_PATH too.  Each entry carries the root it should be
    resolved relative to (a PathDep is relative to the DECLARING project's
    root, not the top-level one).  Dedup is by dep name, nearest-wins (a
    project's own direct dep shadows the same name pulled in transitively),
    and a [visited] set guards against dependency cycles.
    [swap = (name, dir)] takes that package from [dir], whatever version is
    installed, and walks the dependencies [dir] declares ([forge impact]). *)
let collect_transitive_deps ?coords ?swap visited (root, deps) =
  (* Walk the dependency graph BREADTH-FIRST by depth, so a SHALLOWER dep
     always shadows a same-named dep reachable only through a deeper path.
     In particular every DIRECT dep of the root is claimed before any
     transitive dep is examined, so the root's own `depot = { path = ... }`
     wins over a sibling's `depot = { git = ... }`.

     The previous DEPTH-FIRST walk descended into the first sibling's own
     deps before visiting later direct siblings: for `deps = [bastion; depot]`
     where bastion depends on depot-via-git, it visited+claimed bastion's git
     `depot` first (which resolves to the empty CAS dir `~/.march/cas/deps/depot`
     and contributes NO lib path), so the root's direct path `depot` was
     dropped as already-visited — leaving depot's lib entirely off
     MARCH_LIB_PATH and every `import Depot` / depot constructor unresolvable.

     [visited] dedups by dep NAME (nearest-depth-wins); ordering of the result
     is depth-major, declared order within a depth, which is deterministic and
     keeps direct deps first on the search path. *)
  let out = ref [] in
  let frontier = ref [ (root, deps) ] in
  while !frontier <> [] do
    let level = !frontier in
    frontier := [];
    (* Pass A: claim every not-yet-seen dep at THIS depth before descending. *)
    let level_entries =
      List.concat_map (fun (root, deps) ->
          List.filter_map (fun (dep_name, dep) ->
              if Hashtbl.mem visited dep_name then None
              else begin
                Hashtbl.add visited dep_name ();
                let dep = match swap with
                  | Some (name, dir) when name = dep_name -> Project.PathDep dir
                  | _ -> dep in
                Some (root, dep_name, dep)
              end)
            deps)
        level
    in
    out := !out @ level_entries;
    (* Pass B: enqueue the next depth from the deps just claimed. *)
    frontier :=
      List.filter_map (fun (root, dep_name, dep) ->
          (* [coords]: descend into the LOCKED version of each dep. Without
             it the locator only has its fallbacks, which refuse a container
             holding several versions (and, offline, find nothing at all), so
             a dep's own deps were silently missed. *)
          match installed_dep_root ?coords ~root (dep_name, dep) with
          | Some dep_dir when Sys.file_exists (Filename.concat dep_dir "forge.toml") ->
            (match Project.load_from_dir dep_dir with
             | Ok dep_proj -> Some (dep_dir, dep_proj.Project.deps)
             | Error _ -> None)
          | _ -> None)
        level_entries
  done;
  !out

(** The declared dependencies a build sees: prod [deps] for a release build,
    plus [dev-deps] and [dev-only-deps] otherwise. *)
let build_scope ~release proj =
  if release then proj.Project.deps
  else proj.Project.deps @ proj.Project.dev_deps @ proj.Project.dev_only_deps

(** The MARCH_LIB_PATH directories used for every invocation
    of the [march] compiler.  Contains the project's own lib/, any dep lib
    roots (scoped by environment) — walked transitively — and config/ when
    present.

    [release=true]  → only prod [deps] are on the path (ships to users).
    [release=false] → [deps] + [dev-deps] + [dev-only-deps] are included. *)
let lib_paths ?(release=false) ?swap proj =
  let lib_dir    = Filename.concat proj.Project.root "lib" in
  let config_dir = Filename.concat proj.Project.root "config" in
  (* Collect deps for the current build scope. *)
  let scoped_deps = build_scope ~release proj in
  (* The dep coordinates this project locked, read once: they locate each
     version-keyed dep directory for both the transitive walk and the lib
     paths. *)
  let coords = Project.dep_coords ~project_root:proj.Project.root in
  let visited = Hashtbl.create 16 in
  let transitive_deps =
    collect_transitive_deps ~coords ?swap visited (proj.Project.root, scoped_deps) in
  (* A dependency's lib/ may group modules into subfolders exactly like the
     primary package (e.g. lib/api, lib/wire).  The module resolver searches
     each lib path flatly, so expand every dep lib root into the root plus all
     of its descendant directories — mirroring [collect_lib_dirs lib_dir] for
     the primary package below.  Without this, a reorganised dependency's
     internal cross-module imports fail with "Module not found" in consumers. *)
  let dep_lib_paths = List.concat_map
    (fun (root, dep_name, dep) -> dep_to_lib_paths ~coords ~root (dep_name, dep))
    transitive_deps in
  let gen_dir = Filename.concat proj.Project.root ".forge/generated" in
  dep_lib_paths @ collect_lib_dirs lib_dir
  @ (if Sys.file_exists gen_dir then [gen_dir] else [])
  @ (if Sys.file_exists config_dir then [config_dir] else [])

(* ── Dependency grants (ocap phase 6, plan decisions 3 and 13) ──────────

   A dep's [grant = [...]] in the project's own forge.toml reaches the
   compiler as a file, [<project>/.forge/dep-grants], named by
   MARCH_DEP_GRANTS: one line per granted package,
   [<package>\t<lib root>\t<manifest>:<line>\t<scope text>] (format and
   loader: lib/caps/dep_grants.ml), named by a digest of its text.  A grant
   in a dependency's own forge.toml is written too, as a six-field nested
   grant line ([nested_grant_lines]).
   With no grant in scope no file is written and the variable is not set,
   so a grant-free build's prefix and cache keys are exactly what they were
   before grants. *)

(** A grant forge cannot place: the dep's library root is not installed, or
    not on the MARCH_LIB_PATH the command runs with.  Skipping it would run
    the dep ungranted, so it is an error naming the grant's forge.toml line
    ([forge/bin/main.ml] reports it as a command error). *)
exception Grant_error of string

(* The grants file for one exact text: content-addressed, so commands with
   different scopes (dev, release, test with test-deps, install, the REPL,
   a notebook) running at once on one project never read each other's
   grants, and a reader never sees a half-written file. *)
let dep_grants_file proj text =
  Filename.concat proj.Project.root
    (Filename.concat ".forge" ("dep-grants-" ^ Digest.to_hex (Digest.string text)))

(* The root directory a dep puts on MARCH_LIB_PATH: the first entry
   [dep_to_lib_paths] gives it ([collect_lib_dirs] lists the root itself
   first among its sorted subdirectories). *)
let dep_lib_root ?coords ~root (dep_name, dep) =
  match dep with
  | Project.PathDep rel_path ->
    let abs_path =
      if Filename.is_relative rel_path then Filename.concat root rel_path else rel_path in
    let d = Filename.concat abs_path "lib" in
    if Sys.file_exists d then Some d
    else if Sys.file_exists abs_path then Some abs_path
    else None
  | Project.GitTagDep _ | Project.GitBranchDep _ | Project.GitRevDep _
  | Project.RegistryDep _ ->
    Project.git_dep_lib_path ?coords dep_name

let abs_path p = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p

let real p = try Unix.realpath p with Unix.Unix_error _ -> p

(* [dir] is [root] or under it. *)
let within ~root dir =
  dir = root || String.starts_with ~prefix:(root ^ "/") dir

(** The nested grants: for every package A in [scope]'s transitive closure
    and every dep B that A's own forge.toml grants, one six-field line
    [<B>\t<B root>\t<A manifest>:<line>\t<grant>\t<A>\t<A root>].  B's root
    is the install the build loads under that name (nearest wins, as
    {!collect_transitive_deps} decides): A's calls reach that one.  A or B
    not installed, or not on [on_path], is a [Grant_error] at A's line. *)
let nested_grant_lines ~coords ~root ~on_path scope : string list =
  let closure = collect_transitive_deps ~coords (Hashtbl.create 16) (root, scope) in
  let lib_root_of (decl_root, name, dep) =
    Option.map (fun r -> real (abs_path r)) (dep_lib_root ~coords ~root:decl_root (name, dep))
  in
  List.concat_map (fun ((a_decl_root, a_name, a_dep) as a_entry) ->
      match installed_dep_root ~coords ~root:a_decl_root (a_name, a_dep) with
      | Some a_dir when Sys.file_exists (Filename.concat a_dir "forge.toml") -> (
        match Project.load_from_dir a_dir with
        | Error err ->
          (* A manifest forge cannot read is tolerated (the transitive scan
             skips it too), unless it grants something: a grant that cannot
             be read cannot be applied, and dropping it would run A's calls
             into its dependency unlimited. *)
          let manifest = Filename.concat (real (abs_path a_dir)) "forge.toml" in
          let text =
            try In_channel.with_open_bin manifest In_channel.input_all with Sys_error _ -> ""
          in
          let mentions_grant =
            let n = String.length text in
            let rec go i = i + 5 <= n && (String.sub text i 5 = "grant" || go (i + 1)) in
            go 0
          in
          if mentions_grant then
            raise (Grant_error (Printf.sprintf
              "%s: the forge.toml of '%s' could not be read (%s), and it grants its \
               dependencies something, so those grants cannot be applied; fix that \
               manifest or use another version of '%s'"
              manifest a_name err a_name))
          else []
        | Ok a_proj ->
          (match Project.grant_conflict a_proj with
           | Some msg -> raise (Grant_error (Filename.concat a_dir "" ^ msg))
           | None -> ());
          let a_manifest = Filename.concat (real (abs_path a_dir)) "forge.toml" in
          List.filter_map (fun (b_name, _) ->
              match Project.grant_of a_proj b_name with
              | None -> None
              | Some (grant, line) ->
                let text = if grant = [] then "()" else String.concat ", " grant in
                let fail why =
                  raise (Grant_error (Printf.sprintf
                    "%s:%d: '%s' grants its dependency '%s' `%s`, but %s, so the grant \
                     cannot be applied"
                    a_manifest line a_name b_name text why))
                in
                let placed what = function
                  | None -> fail (what ^ " is not installed (run `forge deps`)")
                  | Some r when not (List.exists (fun d -> within ~root:r d) on_path) ->
                    fail (Printf.sprintf "the library root %s of %s is not on the \
                                          MARCH_LIB_PATH this command uses" r what)
                  | Some r -> r
                in
                let b_entry = List.find_opt (fun (_, n, _) -> n = b_name) closure in
                let b_root =
                  placed (Printf.sprintf "'%s'" b_name) (Option.bind b_entry lib_root_of)
                in
                let a_root = placed (Printf.sprintf "'%s'" a_name) (lib_root_of a_entry) in
                Some (String.concat "\t"
                        [ b_name; b_root; Printf.sprintf "%s:%d" a_manifest line; text;
                          a_name; a_root ]))
            a_proj.Project.deps)
      | _ -> [])
    closure

(** The grants file's text for the deps of [scope] that the project grants
    and whose library root is on [lib_paths] (or contains a directory on
    it: a dep forge does not put on the path is governed by nothing the
    build loads, and the compiler would reject its line), or [None] when
    there is none.  Roots are real paths, as the compiler stores them; the
    manifest is the project's forge.toml as an absolute path. *)
let dep_grants_text ~scope ~lib_paths proj : string option =
  (match Project.grant_conflict proj with
   | Some msg -> raise (Grant_error (Filename.concat proj.Project.root "" ^ msg))
   | None -> ());
  let coords = Project.dep_coords ~project_root:proj.Project.root in
  let root = abs_path proj.Project.root in
  let manifest = Filename.concat (real root) "forge.toml" in
  let on_path = List.map (fun d -> real (abs_path d)) lib_paths in
  let seen = Hashtbl.create 8 in
  let lines =
    List.filter_map (fun (name, dep) ->
        if Hashtbl.mem seen name then None
        else begin
          Hashtbl.replace seen name ();
          match Project.grant_of proj name with
          | None -> None
          | Some (grant, line) ->
            match dep_lib_root ~coords ~root (name, dep) with
            | None ->
              raise (Grant_error (Printf.sprintf
                "%s:%d: dependency '%s' is granted `%s`, but it is not installed (run \
                 `forge deps`), so the grant cannot be applied"
                manifest line name (if grant = [] then "()" else String.concat ", " grant)))
            | Some lib_root ->
              let lib_root = real (abs_path lib_root) in
              if not (List.exists (fun d -> within ~root:lib_root d) on_path) then
                raise (Grant_error (Printf.sprintf
                  "%s:%d: dependency '%s' is granted `%s`, but its library root %s is not \
                   on the MARCH_LIB_PATH this command uses, so the grant cannot be applied"
                  manifest line name (if grant = [] then "()" else String.concat ", " grant)
                  lib_root))
              else
                let text = if grant = [] then "()" else String.concat ", " grant in
                Some (Printf.sprintf "%s\t%s\t%s:%d\t%s" name lib_root manifest line text)
        end)
      scope
  in
  let lines = lines @ nested_grant_lines ~coords ~root ~on_path scope in
  if lines = [] then None
  else
    Some
      (String.concat "\n"
         (("# Dependency grants, written by forge from " ^ manifest ^ ". Do not edit.") :: lines)
       ^ "\n")

(** Write the project's grants file for [scope] and [lib_paths] and return
    the shell assignment that points the compiler at it,
    [MARCH_DEP_GRANTS='<abs path>' ], or [""] when no dep in scope is
    granted.  The file is named by its contents ([dep_grants_file]) and
    written through a unique temporary file renamed into place, so it is
    never seen half-written and never changes once it exists.  Files are
    never deleted here: another command may still name one.  Raises
    [Grant_error] for a grant it cannot place. *)
let dep_grants_env ~scope ~lib_paths proj : string =
  match dep_grants_text ~scope ~lib_paths proj with
  | None -> ""
  | Some text ->
    let file = abs_path (dep_grants_file proj text) in
    let current = try Some (Project.read_file file) with Sys_error _ -> None in
    if current <> Some text then begin
      let dir = Filename.dirname file in
      Project.mkdir_p dir;
      let tmp = Filename.temp_file ~temp_dir:dir "dep-grants." ".tmp" in
      let oc = open_out_bin tmp in
      output_string oc text;
      close_out oc;
      Sys.rename tmp file
    end;
    Printf.sprintf "MARCH_DEP_GRANTS=%s " (Filename.quote file)

(** The grants file a prefix built by {!dep_grants_env} names, if any:
    the inverse of its [Filename.quote].  [check_all_cache_key] hashes that
    file's contents, so the key covers exactly what the compiler reads. *)
let dep_grants_file_of_env (env : string) : string option =
  let tag = "MARCH_DEP_GRANTS='" in
  let n = String.length env and tl = String.length tag in
  let rec find i =
    if i + tl > n then None
    else if String.sub env i tl = tag then Some (i + tl)
    else find (i + 1)
  in
  match find 0 with
  | None -> None
  | Some start ->
    (* Filename.quote: '...' with each ' written as '\'' *)
    let b = Buffer.create 64 in
    let rec go i =
      if i >= n then None
      else if env.[i] = '\'' then
        if i + 3 < n && String.sub env i 4 = "'\\''" then (Buffer.add_char b '\''; go (i + 4))
        else Some (Buffer.contents b)
      else (Buffer.add_char b env.[i]; go (i + 1))
    in
    go start

(** [lib_paths] as the shell prefix every [march] invocation runs under:
    [MARCH_LIB_PATH=...], behind the resolved toolchain's PATH entry, and
    [MARCH_DEP_GRANTS] when the project grants a dep in scope.  [~grants:false]
    leaves grants out: `forge audit` analyzes each dependency in its own
    scope, where its own forge.toml's grants do not apply (plan Q1) and
    must not be written into its tree. *)
let lib_path_env ?(release=false) ?(grants=true) ?swap proj =
  let all_lib_paths = lib_paths ~release ?swap proj in
  (* Put the resolved toolchain (project .march-version pin, else global) first
     on PATH so the bare `march` in the commands below uses the pinned version.
     Quote each path so a metachar in a project/dep path can't inject shell. *)
  let toolchain_pfx = match Toolchain.path_prefix () with Ok p -> p | Error _ -> "" in
  let quoted = String.concat ":" (List.map Filename.quote all_lib_paths) in
  (* [refine] rlimit reaches every march forge runs through this prefix. *)
  let rlimit =
    match proj.Project.refine_rlimit with
    | Some n -> Printf.sprintf "MARCH_REFINE_RLIMIT=%d " n
    | None -> ""
  in
  let grants_env =
    if grants then dep_grants_env ~scope:(build_scope ~release proj) ~lib_paths:all_lib_paths proj
    else ""
  in
  Printf.sprintf "%s%s%sMARCH_LIB_PATH=%s " toolchain_pfx rlimit grants_env quoted

(** Online half of [deps_preflight]: re-hash every cached git/registry tree
    this command will use against forge.lock and, on a mismatch, re-fetch the
    locked version ([Dep_refetch.refetch]) rather than fail, since the network
    is available. Only a fresh copy that ALSO mismatches is an error (forge.lock
    or the upstream changed; the user must act). A replaced tree gets a
    one-line notice. Nothing else is printed: the offline warnings (missing,
    not locked, unusable lockfile, drift, unverifiable hashes) stay offline,
    because online resolution has its own fallbacks and those cases were never
    errors here. A dep without a lockfile coordinate is not checked: there is
    no recorded hash to check it against.

    After a re-fetch the closure is walked again, since the replaced tree's
    forge.toml may name deps the tampered one did not; each tree is re-fetched
    at most once, which bounds the loop. *)
let online_verify ~scope proj =
  let root = proj.Project.root in
  let toml_content =
    try Project.read_file (Filename.concat root "forge.toml") with Sys_error _ -> "" in
  match Offline_deps.read_state ~project_root:root ~toml_content with
  | Offline_deps.No_lockfile | Offline_deps.Not_a_lockfile -> Ok ()
  | Offline_deps.Lockfile { entries; format; _ } as state ->
    let coords = Project.dep_coords ~project_root:root in
    let refetched = Hashtbl.create 4 in
    let rec pass errors =
      let closure = collect_transitive_deps ~coords (Hashtbl.create 16) (root, scope) in
      let report = Offline_deps.assess ~verify:true ~state closure in
      let replaced = ref false in
      let errors =
        List.fold_left (fun errors (name, _dep, status) ->
            match status with
            | Offline_deps.Present
                { dir; label; verdict = Offline_deps.Mismatch { expected; actual } }
              when not (Hashtbl.mem refetched dir) ->
              Hashtbl.add refetched dir ();
              (match List.find_opt (fun (e : Resolver_lockfile.entry) ->
                   e.Resolver_lockfile.name = name) entries with
               | None ->
                 Offline_deps.mismatch_error ~name ~label ~dir ~expected ~actual
                 :: errors
               | Some e ->
                 match Dep_refetch.refetch ~format e ~dest:dir ~cached_actual:actual with
                 | Ok () ->
                   replaced := true;
                   Printf.eprintf
                     "note: dependency `%s` (%s): the cached copy did not match \
                      forge.lock (modified or corrupted); replaced it with a \
                      freshly fetched copy that does\n%!"
                     name label;
                   errors
                 | Error msg -> msg :: errors)
            | _ -> errors)
          errors report
      in
      if !replaced then pass errors else errors
    in
    match List.rev (pass []) with
    | [] -> Ok ()
    | errs -> Error (String.concat "\n" errs)

(** Dependency preflight, run ONCE per invocation by every compile-shaped
    command (build, check, run, test, bench) before it assembles
    MARCH_LIB_PATH. Every cached git/registry tree the command will use is
    re-hashed against forge.lock's [hash] in both modes; what a mismatch does
    differs:
    - online, the tree is re-fetched and re-verified ([online_verify]);
    - offline, it is an error (there is nothing to re-fetch from).

    Offline, the lockfile is also the only source of dependency identity, so
    the offline path additionally
    - reports an unusable lockfile ONCE (absent, or not a lockfile at all)
      rather than one warning per dependency that buries the cause;
    - warns once if forge.toml has drifted from forge.lock;
    - re-extracts any registry dep whose tree is gone but whose tarball is in
      the tarball cache;
    - warns, per dependency, about each one it will leave off MARCH_LIB_PATH
      (not locked, or locked but not cached), predicting the `Unknown module`
      error that will follow if it is imported;
    - re-hashes every cached git/registry tree it will use against forge.lock
      and returns [Error] on a mismatch: a missing dep fails loudly later, but
      a WRONG one would build quietly.
    [scope] is the command's declared dependency set (e.g. deps + dev-deps);
    the check walks it transitively, exactly as [lib_path_env] does.
    `specs/2026-09-11-forge-offline-and-versioned-dep-cache-design.md` §3, §4. *)
let deps_preflight ~scope proj =
  if scope = [] then Ok ()
  else if not (Net_gate.is_offline ()) then online_verify ~scope proj
  else begin
    let root = proj.Project.root in
    let toml_content =
      try Project.read_file (Filename.concat root "forge.toml") with Sys_error _ -> "" in
    let state = Offline_deps.read_state ~project_root:root ~toml_content in
    let needs_lock = List.exists (fun (_, d) -> not (Offline_deps.is_path_dep d)) scope in
    let state_ok =
      match Offline_deps.state_error ~project_root:root state with
      | Some msg when needs_lock -> Printf.eprintf "error: %s\n%!" msg; false
      | _ -> true
    in
    (match state with
     | Offline_deps.Lockfile { drifted = true; _ } ->
       Printf.eprintf "%s\n%!" Offline_deps.drift_warning
     | _ -> ());
    (match state with
     | Offline_deps.Lockfile { entries; format; _ } ->
       List.iter (fun (name, v, r) ->
           match r with
           | Ok dir ->
             Printf.eprintf "note: offline: restored %s %s from the tarball cache into %s\n%!"
               name v dir
           | Error msg -> Printf.eprintf "warning: %s\n%!" msg)
         (Offline_deps.restore_registry_trees ~format entries)
     | _ -> ());
    let coords = Project.dep_coords ~project_root:root in
    let closure = collect_transitive_deps ~coords (Hashtbl.create 16) (root, scope) in
    let report = Offline_deps.assess ~verify:true ~state closure in
    let mismatches = ref [] and unverified = ref [] in
    List.iter (fun (name, _dep, status) ->
        match status with
        | Offline_deps.Present { dir; label; verdict } ->
          (match verdict with
           | Offline_deps.Verified -> ()
           | Offline_deps.Mismatch { expected; actual } ->
             mismatches :=
               Offline_deps.mismatch_error ~name ~label ~dir ~expected ~actual
               :: !mismatches
           | Offline_deps.Unverifiable why ->
             unverified := Printf.sprintf "%s (%s)" name why :: !unverified)
        | Offline_deps.Path_present _ | Offline_deps.Path_absent _ -> ()
        | (Offline_deps.Missing _ | Offline_deps.Not_locked _) as st ->
          (* With no usable lockfile, the single state error above already
             explains every one of these. *)
          if state_ok then
            Option.iter (fun w -> Printf.eprintf "%s\n%!" w)
              (Offline_deps.skip_warning name st))
      report;
    if !unverified <> [] then
      Printf.eprintf "note: offline: %d dependenc%s could not be integrity-checked: %s\n%!"
        (List.length !unverified)
        (if List.length !unverified = 1 then "y" else "ies")
        (String.concat ", " (List.rev !unverified));
    match List.rev !mismatches with
    | [] -> Ok ()
    | errs -> Error (String.concat "\n" errs)
  end

(** Run [cmd] with its stderr captured to a temp file.
    Re-emits the captured content to forge's own stderr (with colour when the
    terminal supports it), then returns [(exit_code, captured_content)]. *)
let run_capturing_stderr cmd =
  let color_env =
    if Unix.isatty Unix.stderr then "MARCH_COLOR=always " else ""
  in
  let tmp = Filename.temp_file "forge_diag" ".tmp" in
  let rc =
    Sys.command (Printf.sprintf "%s%s 2>%s" color_env cmd (Filename.quote tmp))
  in
  let content =
    try
      let ic = open_in tmp in
      let n  = in_channel_length ic in
      let s  = Bytes.create n in
      really_input ic s 0 n;
      close_in ic;
      Bytes.to_string s
    with Sys_error _ -> ""
  in
  output_string stderr content;
  flush stderr;
  (try Sys.remove tmp with Sys_error _ -> ());
  (rc, content)

(** [s] with its ANSI SGR sequences ([ESC [ ... m]) removed. *)
let strip_ansi s =
  let b = Buffer.create (String.length s) in
  let i = ref 0 and n = String.length s in
  while !i < n do
    if s.[!i] = '\027' && !i + 1 < n && s.[!i + 1] = '[' then begin
      i := !i + 2;
      while !i < n && s.[!i] <> 'm' do incr i done;
      if !i < n then incr i
    end else begin
      Buffer.add_char b s.[!i]; incr i
    end
  done;
  Buffer.contents b

(** Count ERROR/WARNING diagnostic headers in captured compiler stderr.
    Handles both the rich block format ("-- TYPE MISMATCH --- file") and the simple
    one-liner format ("file:line:col: error: msg"). *)
let count_diagnostics content =
  let has_sub s sub =
    let sl = String.length s and bl = String.length sub in
    let found = ref false and i = ref 0 in
    while not !found && !i + bl <= sl do
      if String.sub s !i bl = sub then found := true;
      incr i
    done;
    !found
  in
  (* A rendered header is `-- <TITLE> --…`, the title upper-case letters,
     spaces and colons: an error's title is its category (`TYPE MISMATCH`,
     `CAPABILITY`, …), a warning's starts `WARNING`, a hint's `HINT`
     (lib/errors/errors.ml's [header_severity] is the same rule). *)
  let header l =
    let n = String.length l in
    let rec title_end i =
      if i < n && (match l.[i] with 'A' .. 'Z' | ' ' | ':' -> true | _ -> false)
      then title_end (i + 1) else i in
    if n < 6 || String.sub l 0 3 <> "-- " then None
    else
      let e = title_end 3 in
      if e > 4 && e + 1 < n && l.[e] = '-' && l.[e + 1] = '-' && l.[e - 1] = ' '
      then Some (String.sub l 3 (e - 4)) else None
  in
  List.fold_left (fun (e, w) raw ->
    let l = strip_ansi raw in
    match header l with
    | Some t when String.starts_with ~prefix:"WARNING" t -> (e, w + 1)
    | Some t when String.starts_with ~prefix:"HINT" t -> (e, w)
    | Some _ -> (e + 1, w)
    | None ->
    if has_sub l ": error: "   then (e + 1, w)
    else if has_sub l ": warning: " then (e, w + 1)
    else (e, w)
  ) (0, 0) (String.split_on_char '\n' content)

(** Print the build/check summary line: wall time plus counts when non-zero.
    Example outputs:
      "  0.23s"
      "  3 errors, 1 warning — 0.47s" *)
let print_build_summary ~t0 ~errors ~warnings =
  let elapsed  = Unix.gettimeofday () -. t0 in
  let time_str = Printf.sprintf "%.2fs" elapsed in
  let parts =
    (if errors   > 0 then
       [Printf.sprintf "%d error%s"   errors   (if errors   = 1 then "" else "s")]
     else [])
    @
    (if warnings > 0 then
       [Printf.sprintf "%d warning%s" warnings (if warnings = 1 then "" else "s")]
     else [])
  in
  if parts = [] then
    Printf.printf "  %s\n%!" time_str
  else
    Printf.printf "  %s \xe2\x80\x94 %s\n%!" (String.concat ", " parts) time_str

let run_capture = Compiler_identity.run_capture
let resolve_march = Compiler_identity.resolve_march
let compiler_identity = Compiler_identity.compiler_identity

(** The directories a prefix built by {!lib_path_env} puts on
    MARCH_LIB_PATH, in order: the inverse of its [':'-joined Filename.quote].
    [check_all_cache_key] hashes the sources under them, so the key covers
    what the compiler reads from the library path, not just its spelling. *)
let lib_dirs_of_env (env : string) : string list =
  let tag = "MARCH_LIB_PATH=" in
  let n = String.length env and tl = String.length tag in
  let rec find i =
    if i + tl > n then None
    else if String.sub env i tl = tag
         && (i = 0 || env.[i - 1] = ' ') then Some (i + tl)
    else find (i + 1)
  in
  match find 0 with
  | None -> []
  | Some start ->
    (* A value is quoted segments ('...', each ' written as '\'') and bare
       characters, ':' separating entries, ending at an unquoted space. *)
    let items = ref [] and cur = Buffer.create 64 in
    let flush () =
      if Buffer.length cur > 0 then items := Buffer.contents cur :: !items;
      Buffer.clear cur in
    let rec bare i =
      if i >= n || env.[i] = ' ' then ()
      else match env.[i] with
        | ':' -> flush (); bare (i + 1)
        | '\'' -> quoted (i + 1)
        | '\\' when i + 1 < n -> Buffer.add_char cur env.[i + 1]; bare (i + 2)
        | c -> Buffer.add_char cur c; bare (i + 1)
    and quoted i =
      if i >= n then ()
      else if env.[i] = '\'' then bare (i + 1)
      else (Buffer.add_char cur env.[i]; quoted (i + 1))
    in
    bare start;
    flush ();
    List.rev !items

(** Every source the compiler can read from library directory [dir]: each
    [.march] file and its [.march.spans] sidecar, walked like the resolver's
    [collect_lib_files] (dot entries skipped, unreadable directories empty,
    sorted).  Over-including only costs a cache miss; under-including is a
    stale hit. *)
let lib_dir_sources dir =
  let rec walk ancestors acc d =
    match March_fswalk.Fswalk.enter ancestors d with
    | None -> acc
    | Some ancestors ->
    let entries = try Sys.readdir d with Sys_error _ -> [||] in
    Array.sort compare entries;
    Array.fold_left (fun acc name ->
        if String.length name > 0 && name.[0] = '.' then acc
        else
          let p = Filename.concat d name in
          match Sys.is_directory p with
          | true -> walk ancestors acc p
          | false ->
            if Filename.check_suffix p ".march" || Filename.check_suffix p ".march.spans"
            then p :: acc else acc
          | exception Sys_error _ -> acc)
      acc entries
  in
  if Sys.file_exists dir && Sys.is_directory dir
  then List.rev (walk March_fswalk.Fswalk.root [] dir) else []

(** Digest [files]' sorted paths + contents + [lib_path_env], so any edit to
    a checked file, a change to MARCH_LIB_PATH or a different compiler
    ([compiler_id], {!compiler_identity}) invalidates the cache below.

    Every source under each MARCH_LIB_PATH directory ({!lib_dir_sources}) is
    hashed by path and contents too, so editing a `path = "../foo"`
    dependency in place re-checks.  On forgepm (~600 files, four
    dependencies) that costs a few milliseconds; see
    specs/progress/2026-12-02-forge-check-cache-needs-zero-warnings.md.

    The dependency-grants file the prefix names (MARCH_DEP_GRANTS) is hashed
    by contents: a narrowed grant must re-check.  A prefix with no grants
    adds nothing. *)
let check_all_cache_key ?(library = false) ~lib_path_env ~compiler_id files =
  let buf = Buffer.create 4096 in
  (* Each file by path and the digest of its bytes ([Digest.file] reads it
     in C, without copying it into the buffer). *)
  let add_file f =
    Buffer.add_string buf f;
    Buffer.add_char buf '\x00';
    Buffer.add_string buf
      (try Digest.to_hex (Digest.file f) with Sys_error _ -> "<unreadable>");
    Buffer.add_char buf '\x00' in
  (* v2: entries carry replayable diagnostics and the key covers the
     library path's sources. *)
  Buffer.add_string buf "forge-check-cache v2\x00";
  (* The compiler too: a new compiler can add checks (ocap phase 3 ran the
     capability ceiling and host scopes under `march check`), and a marker
     written by the old one must not skip them. *)
  Buffer.add_string buf ("\x00compiler:" ^ compiler_id ^ "\x00");
  (* `--library` adds warnings, which the pass marker replays. *)
  if library then Buffer.add_string buf "\x00library\x00";
  List.iter add_file (List.sort String.compare files);
  Buffer.add_string buf lib_path_env;
  List.iter (fun dir ->
      Buffer.add_string buf ("\x00libdir:" ^ dir ^ "\x00");
      List.iter add_file (lib_dir_sources dir))
    (lib_dirs_of_env lib_path_env);
  (match dep_grants_file_of_env lib_path_env with
   | None -> ()
   | Some f ->
     Buffer.add_string buf "\x00grants:";
     Buffer.add_string buf (try Project.read_file f with Sys_error _ -> "<unreadable>"));
  Digest.to_hex (Digest.string (Buffer.contents buf))

(** The check cache's entry for [key]: [<key>.pass] holds the diagnostics a
    passing check printed with ANSI colour removed (empty when it printed
    none), and [<key>.pass.color] the same text as it was coloured, present
    only when the run that wrote the entry coloured it. *)
let check_pass_path ~cache_dir key = Filename.concat cache_dir (key ^ ".pass")

let write_atomically path text =
  let tmp = path ^ ".tmp." ^ string_of_int (Unix.getpid ()) in
  let oc = open_out_bin tmp in
  output_string oc text;
  close_out oc;
  Sys.rename tmp path

(** Typecheck every file in [files] together in a single [march check]
    subprocess, so the stdlib and any shared imports are parsed and
    typechecked once instead of once per file.

    A passing check (exit 0, no errors) is cached under [cache_dir], warnings
    and hints included: a repeat call with nothing changed does not run
    [march] at all, replays the stored diagnostics to stderr and returns the
    same counts, so the summary line and the exit status are unchanged
    (the compiler's own CAS replays a compile's diagnostics the same way,
    [Cas.store_diagnostics]).  A check with errors is never cached.

    The replay is coloured only where forge would have coloured the live run
    (stderr is a terminal) and the entry holds the coloured text; otherwise
    it is the plain text.
    Returns [(n_failed, total_errors, total_warnings)]; n_failed is 0 or 1
    since all files are checked as one combined module. *)
(* [library]: the files are a `type = "lib"` package's, checked with
   `march check --library` (its library-only lint, `capture_bare_callback`).
   Not for an app's orphan modules: an app's public function is called from
   its own package, where the call site's fix edits it. *)
let check_all ?(library = false) ~lib_path_env ~cache_dir files =
  if files = [] then (0, 0, 0)
  else begin
    let compiler_id = compiler_identity ~toolchain_prefix:lib_path_env in
    let key = check_all_cache_key ~library ~lib_path_env ~compiler_id files in
    let pass = check_pass_path ~cache_dir key in
    let color_path = pass ^ ".color" in
    match (try Some (Project.read_file pass) with Sys_error _ -> None) with
    | Some plain ->
      let text =
        if plain <> "" && Unix.isatty Unix.stderr then
          (try Project.read_file color_path with Sys_error _ -> plain)
        else plain in
      output_string stderr text;
      flush stderr;
      let (e, w) = count_diagnostics plain in
      (0, e, w)
    | None ->
      let quoted = String.concat " " (List.map Filename.quote files) in
      let cmd =
        Printf.sprintf "%smarch check%s %s" lib_path_env (if library then " --library" else "") quoted in
      let (rc, content) = run_capturing_stderr cmd in
      let (e, w) = count_diagnostics content in
      if rc = 0 && e = 0 then begin
        let plain = strip_ansi content in
        (try
           Project.mkdir_p cache_dir;
           (* The colour copy first: a reader that sees [.pass] may look for it. *)
           if plain <> content then write_atomically color_path content
           else (try Sys.remove color_path with Sys_error _ -> ());
           write_atomically pass plain
         with Sys_error _ | Unix.Unix_error _ -> ())
      end;
      ((if rc = 0 then 0 else 1), e, w)
  end

(** Cross-target aliases in the compiler's canonical form. *)
let normalise_target = function
  | "linux/x86_64" | "linux-x86_64" -> "linux/amd64"
  | "linux/aarch64" | "linux-arm64" -> "linux/arm64"
  | other -> other

let is_linux_cross_target = function
  | Some target ->
    (match normalise_target (String.lowercase_ascii target) with
     | "linux/amd64" | "linux/arm64" -> true
     | _ -> false)
  | None -> false

let is_browser_target target =
  match Option.map String.lowercase_ascii target with
  | Some ("wasm32-unknown-unknown" | "wasm-browser" | "browser") -> true
  | _ -> false

let native_ffi_os = lazy (
  match Result.map String.trim (Toolchain.capture "uname -s") with
  | Ok "Darwin" -> Some Project.Macos
  | Ok "Linux" -> Some Project.Linux
  | _ -> None)

let active_ffi_bindings ?target (proj : Project.project) =
  let target_os = lazy (
    if is_linux_cross_target target then Some Project.Linux
    else match Option.map String.lowercase_ascii target with
      | None | Some "native" -> Lazy.force native_ffi_os
      | Some _ -> None)
  in
  List.filter (fun (binding : Project.ffi_binding) ->
      match binding.ffi_os with
      | None -> true
      | Some os -> Some os = Lazy.force target_os) proj.Project.ffi_bindings

exception Ffi_dependency_error of string

(** Load metadata from the packages this build explicitly opts into, using
    the same dependency resolution as the March source search path. *)
let ffi_dependencies ?target ?scope ?(release=false) ~verify proj =
  match List.concat_map (fun b -> b.Project.ffi_dependencies)
          (active_ffi_bindings ?target proj) with
  | [] -> []
  | names ->
    let root = proj.Project.root in
    let scope = Option.value ~default:(build_scope ~release proj) scope in
    if verify then
      (match deps_preflight ~scope proj with
       | Ok () -> ()
       | Error error -> raise (Ffi_dependency_error error));
    let coords = Project.dep_coords ~project_root:root in
    let closure = collect_transitive_deps ~coords (Hashtbl.create 16) (root, scope) in
    let seen = Hashtbl.create 8 in
    List.filter_map (fun name ->
        if Hashtbl.mem seen name then None
        else begin
          Hashtbl.add seen name ();
          let fail error =
            raise (Ffi_dependency_error (Printf.sprintf "%s: [ffi] dependency '%s' %s"
              (Filename.concat root "forge.toml") name error)) in
          let dir = List.find_map (fun (declaring_root, dep_name, dep) ->
              if dep_name = name then
                installed_dep_root ~coords ~root:declaring_root (dep_name, dep)
              else None) closure in
          match dir with
          | None -> fail "is outside the resolved dependency graph"
          | Some dir ->
            match Project.load_from_dir (real (abs_path dir)) with
            | Ok dep -> Some dep
            | Error error -> fail ("could not be loaded: " ^ error)
        end) names

(** Shared and target-specific C shim flags, in declaration order. *)
let c_ffi_flags ?target ?(archives="") ~root proj dependencies =
  let bindings =
    List.concat_map (fun (owner_root, project, imported) ->
      List.map (fun b -> (owner_root, imported, b)) (active_ffi_bindings ?target project))
      ((root, proj, false) :: List.map (fun dep -> (dep.Project.root, dep, true)) dependencies) in
  let relative_to root path =
    if Filename.is_relative path then Filename.concat root path else path in
  let file_flags flag files =
    List.concat_map (fun (root, _, binding) ->
      List.map (fun path -> " " ^ flag ^ " " ^ Filename.quote (relative_to root path))
        (files binding)) bindings in
  let srcs = file_flags "--ffi-c" (fun b -> b.Project.ffi_sources) in
  let inputs = file_flags "--ffi-input" (fun b -> b.Project.ffi_inputs) in
  let browser = is_browser_target target in
  let links = List.concat_map (fun (root, imported, (binding : Project.ffi_binding)) ->
    List.map (fun flag ->
      let flag =
        if flag = "" || not (imported || browser) then flag
        else if String.length flag > 2 &&
                (String.starts_with ~prefix:"-L" flag ||
                 (browser && String.starts_with ~prefix:"-I" flag)) then
          let prefix = String.sub flag 0 2 in
          let dir = String.trim (String.sub flag 2 (String.length flag - 2)) in
          if Filename.is_relative dir then
            let path = Filename.concat root dir in
            prefix ^ (if browser then path else Filename.quote path)
          else flag
        else if flag.[0] <> '-' then relative_to root flag
        else flag
      in
      " --ffi-link " ^ Filename.quote flag) binding.ffi_link) bindings in
  String.concat "" (srcs @ inputs) ^ archives ^ String.concat "" links

let ffi_flags_of ?target ~root proj =
  c_ffi_flags ?target ~root proj (ffi_dependencies ?target ~verify:true proj)

let ffi_rust_crates proj dependencies =
  List.concat_map (fun (dependency, owner) ->
    List.map (fun crate -> (dependency, owner, crate)) owner.Project.ffi_rust)
    ((false, proj) :: List.map (fun owner -> (true, owner)) dependencies)

let rust_ffi_paths ~consumer ~dependency (owner : Project.project) (crate : Project.ffi_rust_crate) =
  let crate_dir =
    if Filename.is_relative crate.frc_path then Filename.concat owner.root crate.frc_path
    else crate.frc_path in
  let target_dir =
    if dependency then
      let digest = Digest.to_hex (Digest.string crate_dir) in
      Filename.concat (abs_path consumer.Project.root) (Filename.concat ".march/build/ffi-rust" digest)
    else Filename.concat crate_dir "target" in
  let archive = Filename.concat target_dir (Filename.concat "release" ("lib" ^ crate.frc_lib ^ ".a")) in
  (crate_dir, target_dir, archive)

let archive_ffi_flag archive = " --ffi-link " ^ Filename.quote archive

let ffi_query_flags ?target ~release proj =
  let dependencies = ffi_dependencies ?target ~release ~verify:false proj in
  let archives =
    if is_linux_cross_target target || is_browser_target target then ""
    else
      ffi_rust_crates proj dependencies
      |> List.filter_map (fun (dependency, owner, crate) ->
        let _, _, archive = rust_ffi_paths ~consumer:proj ~dependency owner crate in
        if Sys.file_exists archive then Some (archive_ffi_flag archive) else None)
      |> String.concat "" in
  c_ffi_flags ?target ~archives ~root:proj.Project.root proj dependencies

(** Full FFI flags for [proj]: the [[ffi]] C sources/links from [ffi_flags_of]
    plus, for each declared [[ffi.rust]] crate, a `cargo build --release` of the
    crate and a --ffi-link to its staticlib archive.  Shared by [forge build] and
    [forge test] so both link the same native shims.  Returns [Error] if the
    Rust build fails or its archive is missing. *)
let ffi_flags_full ?target ?scope ?release (proj : Project.project) : (string, string) result =
  let build_crate ~dependency owner crate =
    let crate_dir, target_dir, archive = rust_ffi_paths ~consumer:proj ~dependency owner crate in
    let build_flags = if dependency then " --locked --target-dir " ^ Filename.quote target_dir else "" in
    let offline_flag = if Net_gate.is_offline () then " --offline" else "" in
    Printf.printf "  [ffi.rust] cargo build --release in %s\n%!" crate_dir;
    let rc = Sys.command
      (Printf.sprintf "cd %s && cargo build --release%s%s 2>&1"
         (Filename.quote crate_dir) offline_flag build_flags)
    in
    if rc <> 0 then
      Error (Printf.sprintf "ffi.rust: cargo build failed (exit %d)" rc)
    else if not (Sys.file_exists archive) then
      Error (Printf.sprintf "ffi.rust: expected archive not found: %s" archive)
    else begin
      Printf.printf "  [ffi.rust] linked %s\n%!" archive;
      Ok (archive_ffi_flag archive)
    end
  in
  try
    let dependencies = ffi_dependencies ?target ?scope ?release ~verify:false proj in
    let crates = ffi_rust_crates proj dependencies in
    let rust_link_flags_result =
      match crates with
      | [] -> Ok ""
      | _ :: _ when is_browser_target target ->
        Error "this project uses [ffi.rust]; Rust bindings for the browser target are not yet supported"
      | _ :: _ when is_linux_cross_target target ->
        (* Cargo emits a host archive here. Cross Rust FFI needs its own build. *)
        Error "this project uses [ffi.rust]; cross-compilation of Rust bindings is \
               not yet supported. Build on Linux, or use `forge deploy hot --so`."
      | crates ->
        List.fold_left (fun acc (dependency, owner, crate) ->
            match acc with
            | Error _ as e -> e
            | Ok flags -> Result.map (fun f -> flags ^ f) (build_crate ~dependency owner crate))
          (Ok "") crates
    in
    Result.map (fun archives ->
      c_ffi_flags ?target ~archives ~root:proj.Project.root proj dependencies)
      rust_link_flags_result
  with Ffi_dependency_error error -> Error error

(** Does a build of [proj] have an FFI step?  [ffi_flags_full] gives "" for a
    project without one, and runs nothing. *)
let needs_ffi (proj : Project.project) = proj.ffi_bindings <> [] || proj.ffi_rust <> []

(** What a command does about the dependencies and the FFI step before it
    hands over to the March program.  The FFI step reads the dependencies, so
    a project that has one is checked here; any other is left to the program. *)
let before_handover ?target ?scope proj : (March_program.deps * string, string) result =
  let checked = Option.value ~default:(build_scope ~release:false proj) scope in
  let check () = deps_preflight ~scope:checked proj in
  if not (needs_ffi proj) then Ok (March_program.Unchecked check, "")
  else
    match check () with
    | Error e -> Error e
    | Ok () -> Result.map (fun flags -> (March_program.Checked, flags)) (ffi_flags_full ?target ?scope proj)

(* The program was there when the dependencies were left to it. *)
let program_gone = "forge-march could not be started, and the dependencies are not checked"

(** Filename extension for a build's output, by target.  Shared by the project
    build and by the single-file [forge run FILE --compiled] path, which names
    a temp output the same way. *)
let output_ext = function
  | Some ("js" | "javascript") -> ".mjs"
  | target when is_browser_target target -> ".wasm"
  | Some t when String.length t >= 4 && String.sub t 0 4 = "wasm" -> ".wasm"
  | _ -> ""

type hcr_build = { prefix : string; public_key : string }

(** What a hot-reload build of [proj] is compiled with; [None] when its
    forge.toml has no complete [hot-reload] section. *)
let hcr_of (proj : Project.project) : hcr_build option =
  match proj.Project.project_type, proj.Project.hot_reload with
  | (Project.App | Project.Tool), Some hr ->
    (match hr.Project.hr_module_prefix, hr.Project.hr_public_key with
     | Some prefix, Some public_key -> Some { prefix; public_key }
     | _ -> None)
  | _ -> None

(** The compiler flags a build passes for the build's own settings: optimisation
    level, [--pmap-threshold], [--target], [--pin-main], [--dump-phases],
    hot-reload and the FFI/protocol/topology flags in [ffi_flags].  Shared by
    [compile_command] and [forge query] ({!Cmd_query}), so a query describes
    the build [forge build] would run. *)
let compile_flags ~ffi_flags ~release ~dump_phases ?target ?hcr ~pin_main () =
  (* A dev build passes no level: since 2026-12-13 the compiler's default is
     the dev build itself, the program at -O0 and the cached runtime objects at
     -O2.  An explicit --opt 0 would compile the runtime at -O0 too, so dev
     programs would run on an unoptimised allocator and scheduler.  A compiler
     older than that default builds at -O2 instead: slower to compile, same
     program.  Release keeps --opt 2, which every compiler understands. *)
  let opt_flag    = if release then " --opt 2" else "" in
  let dump_flag   = if dump_phases then " --dump-phases" else "" in
  let target_flag = match target with Some t -> " --target " ^ t | None -> "" in
  let hcr_flags = match hcr with
    | Some h -> " --hot-reload " ^ h.prefix ^ " --signing-pubkey " ^ h.public_key
    | None -> "" in
  let pin_flag    = if pin_main then " --pin-main" else "" in
  (* Optional List.pmap sequential-fallback cutoff, passed through to the
     compiler.  Sourced from MARCH_PMAP_THRESHOLD so the value can flow
     without a forge.toml schema change. *)
  let pmap_flag =
    match Sys.getenv_opt "MARCH_PMAP_THRESHOLD" with
    | Some v when v <> "" -> " --pmap-threshold=" ^ v
    | _ -> ""
  in
  (* MARCH_JS_INT_CHECK=1 with --target js range-checks Int + - * (the
     compiler's --js-int-check), for finding code that needs more than 53 bits. *)
  let int_check_flag =
    match target, Sys.getenv_opt "MARCH_JS_INT_CHECK" with
    | Some ("js" | "javascript"), Some v when v <> "" && v <> "0" -> " --js-int-check"
    | _ -> ""
  in
  opt_flag ^ pmap_flag ^ target_flag ^ int_check_flag ^ pin_flag ^ dump_flag ^ hcr_flags ^ ffi_flags

(** The shell command that compiles the entry file to [output]. [target] is
    passed as --target <t>; omitting it compiles to a native binary.
    [pin_main] (from forge.toml's [package] pin_main) adds --pin-main; when it
    is false the command is byte-identical to what forge ran before the key
    existed (pinned by forge/test/test_forge.ml's "pin_main" group). *)
let compile_command ~lib_path_env ~ffi_flags ~output ~release ~dump_phases ?target ?hcr
    ~pin_main entry =
  Printf.sprintf "%smarch --compile -o %s%s %s"
    lib_path_env (Filename.quote output)
    (compile_flags ~ffi_flags ~release ~dump_phases ?target ?hcr ~pin_main ())
    (Filename.quote entry)

(** Compile the entry file to [output] (see [compile_command]).
    Returns [(exit_code, n_errors, n_warnings)]. *)
let compile_entry ~lib_path_env ~ffi_flags ~output ~release ~dump_phases ?target ?hcr
    ~pin_main entry =
  let cmd =
    compile_command ~lib_path_env ~ffi_flags ~output ~release ~dump_phases
      ?target ?hcr ~pin_main entry
  in
  let (rc, content) = run_capturing_stderr cmd in
  let (e, w) = count_diagnostics content in
  (rc, e, w)

(** [text] with every occurrence of [sub] replaced by [by]. *)
let replace_all ~sub ~by text =
  let n = String.length text and k = String.length sub in
  if k = 0 then text
  else begin
    let b = Buffer.create n in
    let rec go i =
      if i > n - k then Buffer.add_substring b text i (n - i)
      else if String.sub text i k = sub then (Buffer.add_string b by; go (i + k))
      else (Buffer.add_char b text.[i]; go (i + 1))
    in
    go 0;
    Buffer.contents b
  end

(** A compile running in the background (see [start_compile]). *)
type compile_job = {
  cj_pid : int;
  cj_out : string;          (* its captured stdout *)
  cj_err : string;          (* its captured stderr *)
  cj_staging : string;      (* the directory it writes its output into *)
  cj_output_dir : string;   (* where a successful build's files go *)
}

let staging_prefix = ".forge-compile."

let rm_rf path = ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote path)))

(** Remove staging directories left by a forge that died mid-build: those
    whose pid is no longer running. *)
let sweep_stale_staging dir =
  let entries = try Sys.readdir dir with Sys_error _ -> [||] in
  Array.iter (fun name ->
      let pl = String.length staging_prefix in
      if String.length name > pl && String.sub name 0 pl = staging_prefix then
        match int_of_string_opt (String.sub name pl (String.length name - pl)) with
        | Some pid when pid <> Unix.getpid () ->
          let alive =
            try Unix.kill pid 0; true
            with Unix.Unix_error (Unix.ESRCH, _, _) -> false | Unix.Unix_error _ -> true in
          if not alive then rm_rf (Filename.concat dir name)
        | _ -> ())
    entries

(** Start [compile_command] in the background, its stdout and stderr captured
    to files and its output written into a staging directory next to
    [output] ([<dir>/.forge-compile.<pid>/<basename>]), so a compile that is
    stopped or fails never touches the previous build.  [finish_compile]
    moves a successful build's files into place.  Same colour rule as
    [run_capturing_stderr]. *)
let start_compile ~lib_path_env ~ffi_flags ~output ~release ~dump_phases ?target ?hcr
    ~pin_main entry =
  let output_dir = Filename.dirname output in
  sweep_stale_staging output_dir;
  let staging = Filename.concat output_dir (staging_prefix ^ string_of_int (Unix.getpid ())) in
  rm_rf staging;
  Project.mkdir_p staging;
  let staged_output = Filename.concat staging (Filename.basename output) in
  let cmd =
    compile_command ~lib_path_env ~ffi_flags ~output:staged_output ~release ~dump_phases
      ?target ?hcr ~pin_main entry in
  let color_env = if Unix.isatty Unix.stderr then "MARCH_COLOR=always " else "" in
  let out = Filename.temp_file "forge_compile" ".out" in
  let err = Filename.temp_file "forge_compile" ".err" in
  let fd_out = Unix.openfile out [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o600 in
  let fd_err = Unix.openfile err [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o600 in
  flush stdout; flush stderr;
  let pid =
    Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; color_env ^ cmd |]
      Unix.stdin fd_out fd_err in
  Unix.close fd_out;
  Unix.close fd_err;
  { cj_pid = pid; cj_out = out; cj_err = err; cj_staging = staging; cj_output_dir = output_dir }

let rec wait_job pid =
  match Unix.waitpid [] pid with
  | (_, Unix.WEXITED n) -> n
  | (_, (Unix.WSIGNALED _ | Unix.WSTOPPED _)) -> 255
  | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait_job pid

let read_and_remove path =
  let s = try Project.read_file path with Sys_error _ -> "" in
  (try Sys.remove path with Sys_error _ -> ());
  s

(** Stop a background compile: its children first (the shell may not have
    exec'd [march]), then the shell.  Its output and staging are discarded. *)
let cancel_compile job =
  ignore (Sys.command (Printf.sprintf "pkill -TERM -P %d 2>/dev/null" job.cj_pid));
  (try Unix.kill job.cj_pid Sys.sigterm with Unix.Unix_error _ -> ());
  ignore (wait_job job.cj_pid);
  ignore (read_and_remove job.cj_out);
  ignore (read_and_remove job.cj_err);
  rm_rf job.cj_staging

(** Wait for a background compile, print what it printed (stdout, then its
    stderr), and on success move every file it wrote into the output
    directory.  Returns [(exit_code, n_errors, n_warnings)] like
    [compile_entry]. *)
let finish_compile job =
  let rc = wait_job job.cj_pid in
  (* The compiler names its output (`compiled <path>`): name the real one,
     not the staging directory it wrote into. *)
  let unstage =
    let from = job.cj_staging ^ Filename.dir_sep and into = job.cj_output_dir ^ Filename.dir_sep in
    fun text -> replace_all ~sub:from ~by:into text in
  let out = unstage (read_and_remove job.cj_out) in
  let err = unstage (read_and_remove job.cj_err) in
  output_string stdout out; flush stdout;
  output_string stderr err; flush stderr;
  let moved =
    rc <> 0 ||
    (let entries = try Sys.readdir job.cj_staging with Sys_error _ -> [||] in
     Array.for_all (fun name ->
         let src = Filename.concat job.cj_staging name
         and dst = Filename.concat job.cj_output_dir name in
         if Sys.file_exists dst && Sys.is_directory dst then rm_rf dst;
         try Sys.rename src dst; true
         with Sys_error msg ->
           Printf.eprintf "forge: cannot move %s into place: %s\n%!" src msg;
           false)
       entries) in
  rm_rf job.cj_staging;
  let (e, w) = count_diagnostics err in
  ((if moved then rc else 1), e, w)

(** Find files matching a given extension under [dir], recursively. *)
let find_files_with_ext ext dir =
  let rec walk ancestors acc d =
    if not (Sys.file_exists d) then acc
    else
    match March_fswalk.Fswalk.enter ancestors d with
    | None -> acc
    | Some ancestors ->
      Array.fold_left (fun acc name ->
          let path = Filename.concat d name in
          if is_dir path then walk ancestors acc path
          else if Filename.check_suffix name ext && Sys.file_exists path
          then path :: acc
          else acc)
        acc (Sys.readdir d)
  in
  walk March_fswalk.Fswalk.root [] dir

(** Run preprocessors declared in forge.toml.
    For each [preprocessors] entry (extension → command), find matching files
    under [src_dir], run the command, and write output to [gen_dir].
    Returns the number of files processed. *)
let run_preprocessors ~proj ~src_dir ~gen_dir =
  if proj.Project.preprocessors = [] then 0
  else begin
    Project.mkdir_p gen_dir;
    let count = ref 0 in
    List.iter (fun (ext, command) ->
      let files = find_files_with_ext ext src_dir in
      List.iter (fun input_path ->
        let root_prefix = proj.Project.root ^ "/" in
        let rlen = String.length root_prefix in
        let rel =
          if String.length input_path >= rlen &&
             String.sub input_path 0 rlen = root_prefix
          then String.sub input_path rlen (String.length input_path - rlen)
          else input_path
        in
        let base = Filename.chop_suffix rel ext in
        let output_march = Filename.concat gen_dir (base ^ ".march") in
        let output_spans = Filename.concat gen_dir (base ^ ".march.spans") in
        let output_dir = Filename.dirname output_march in
        Project.mkdir_p output_dir;
        let input_mtime =
          try (Unix.stat input_path).Unix.st_mtime with _ -> 0.0
        in
        let output_mtime =
          try (Unix.stat output_march).Unix.st_mtime with _ -> 0.0
        in
        if input_mtime > output_mtime then begin
          let cmd = Printf.sprintf "%s %s %s %s"
            command
            (Filename.quote input_path)
            (Filename.quote output_march)
            (Filename.quote output_spans)
          in
          let rc = Sys.command cmd in
          if rc = 0 then begin
            Printf.printf "  [preprocess] %s\n%!" rel;
            incr count
          end else
            Printf.eprintf "  [preprocess] error processing %s (exit %d)\n%!" rel rc
        end
      ) files
    ) proj.Project.preprocessors;
    !count
  end

(** Write package.json and run npm install for [js_deps] declared in forge.toml.
    Called before JS compilation so imported npm packages are available.
    No-op when js_deps is empty. *)
let ensure_js_deps ~root (proj : Project.project) =
  if proj.Project.js_deps = [] then Ok ()
  else begin
    let pkg_path = Filename.concat root "package.json" in
    (* Build the deps JSON object. *)
    let deps_json =
      String.concat ",\n    "
        (List.map (fun (name, ver) ->
           Printf.sprintf {|"%s": "%s"|} name ver
         ) proj.Project.js_deps)
    in
    (* Read existing package.json or start with a minimal skeleton. *)
    let existing =
      if Sys.file_exists pkg_path then
        try let ic = open_in pkg_path in
            let n = in_channel_length ic in
            let s = Bytes.create n in
            really_input ic s 0 n; close_in ic; Bytes.to_string s
        with _ -> ""
      else ""
    in
    (* Only write if the deps section would change.
       Simple heuristic: check if every declared dep appears verbatim in the file. *)
    let needs_write =
      not (List.for_all (fun (name, ver) ->
        let needle = Printf.sprintf {|"%s": "%s"|} name ver in
        let len = String.length existing - String.length needle in
        let found = ref false in
        for i = 0 to len do
          if String.sub existing i (String.length needle) = needle then found := true
        done;
        !found
      ) proj.Project.js_deps)
    in
    if needs_write then begin
      let pkg_name = proj.Project.name in
      let pkg_version = proj.Project.version in
      let json =
        Printf.sprintf {|{
  "name": "%s",
  "version": "%s",
  "type": "module",
  "dependencies": {
    %s
  }
}
|} pkg_name pkg_version deps_json
      in
      (try
        let oc = open_out pkg_path in
        output_string oc json; close_out oc;
        Printf.printf "  [js_deps] wrote package.json\n%!"
       with Sys_error msg ->
         Printf.eprintf "  [js_deps] warning: could not write package.json: %s\n%!" msg)
    end;
    match
      Net_gate.command ~what:"run `npm install` for [js_deps]"
        ~remedy:"Build once with network access so npm can populate node_modules/."
        (Printf.sprintf "cd %s && npm install --silent 2>&1" (Filename.quote root))
    with
    | Error e -> Error e
    | Ok rc ->
      Printf.printf "  [js_deps] npm install...\n%!";
      if rc = 0 then Ok ()
      else Error (Printf.sprintf "npm install failed (exit %d)" rc)
  end

(** Protocol evolution (distributed-deploys build step 9): the directory that
    holds each `@[endpoints]` protocol's baseline, `.forge/protocols/<P>.json`,
    written by the compiler on every build (`--emit-protocols`), the way the
    hot-deploy schema baselines are kept. *)
let protocols_dir ~root = Filename.concat root (Filename.concat ".forge" "protocols")

(** The compiler flags that keep [protocols_dir] current and generate each
    protocol's `<P>_Msg.compat()` table from it: every stored baseline as a
    `--protocol-baseline`, and `--emit-protocols` to write the next one.
    Passed only when a source file declares an `@[endpoints]` protocol:
    `--emit-protocols` turns off the compiler's source-level cache exit (it
    must expand the protocols to write them), which every other project keeps. *)
let protocol_flags ?(emit = true) ~root (sources : string list) : string =
  let declares f =
    try
      let ic = open_in_bin f in
      let s = Fun.protect ~finally:(fun () -> close_in ic) (fun () -> really_input_string ic (in_channel_length ic)) in
      let needle = "@[endpoints]" in
      let n = String.length needle in
      let rec go i = i + n <= String.length s && (String.sub s i n = needle || go (i + 1)) in
      go 0
    with Sys_error _ -> false
  in
  if not (List.exists declares sources) then ""
  else begin
    let dir = protocols_dir ~root in
    let stored =
      if Sys.file_exists dir && Sys.is_directory dir then
        List.sort compare
          (List.filter (fun f -> Filename.check_suffix f ".json") (Array.to_list (Sys.readdir dir)))
      else []
    in
    String.concat ""
      (List.map (fun f -> " --protocol-baseline " ^ Filename.quote (Filename.concat dir f)) stored)
    ^ (if emit then " --emit-protocols " ^ Filename.quote dir else "")
  end

(** [topology_pools]: a topology app's build restricted to these pools
    ([march --topology-pools]); [output_suffix] names the artifact
    [<name><suffix>] so the builds of one topology do not overwrite each
    other; [topology_env] picks the overlay the gate digests. A project with a
    topology.toml is always compiled with [--topology .forge/topology.json]:
    its [main] is generated from it (build step 3). [protocol_flags], when
    given, replaces the build's own protocol flags ([protocol_flags] below:
    the compiler's baselines in [.forge/protocols/]): [forge deploy] builds
    against the environment's deploy baselines instead, and must not write
    the compiler's. *)
let build ~release ?(hot_reload=release) ?(dump_phases=false) ?(frozen=false) ?target ?topology_pools
    ?(output_suffix = "") ?topology_env ?(extra_flags = "") ?protocol_flags:protocol_flags_override () =
  let t0 = Unix.gettimeofday () in
  (* Normalize cross-target aliases to the compiler's canonical form and derive
     a per-target output subdir so a Linux build never clobbers the host binary. *)
  let target = Option.map normalise_target target in
  let target_subdir = match target with
    | Some "linux/amd64" -> "linux-amd64"
    | Some "linux/arm64" -> "linux-arm64"
    | _ -> "" in
  match Project.load () with
  | Error msg -> Error msg
  | Ok _ when target_subdir <> ""
              && Sys.command "command -v zig >/dev/null 2>&1" <> 0 ->
    Error (Printf.sprintf
      "cross target %s requires `zig` (used as the C cross-compiler).\n  Install: brew install zig"
      (Option.value ~default:"" target))
  | Ok proj ->
    (* A project with a topology.toml: check it first (section 4 of the
       distributed-deploys plan). Its errors point into the TOML. *)
    match Topology.gate ?env:topology_env ~proj () with
    | Error m -> Error m
    | Ok () ->
    let topology_flags =
      if not (Topology.exists ~root:proj.Project.root) then ""
      else
        " --topology " ^ Filename.quote (Topology.digest_file ~root:proj.Project.root)
        ^ (match topology_pools with
           | Some ps -> " --topology-pools " ^ Filename.quote (String.concat "," ps)
           | None -> "")
    in
    (* --frozen: a lockfile out of date with forge.toml is an error, not a
       silent re-resolve (CI reproducibility). *)
    let lock = Filename.concat proj.Project.root "forge.lock" in
    let drifted =
      Sys.file_exists lock
      && Resolver_lockfile.has_drifted lock
           (Project.read_file (Filename.concat proj.Project.root "forge.toml"))
    in
    if Cmd_licenses.frozen_error ~drifted ~frozen then
      Error "forge.lock is out of date with forge.toml; --frozen forbids re-resolving — run `forge deps`"
    else
    (* Enforce an optional `march = "~> X.Y"` constraint in forge.toml against
       the resolved toolchain — before any download. *)
    match
      match proj.Project.march_req, Toolchain.resolve_version () with
      | Some req, Some resolved -> Toolchain.check_constraint ~resolved ~req
      | Some req, None ->
        Printf.eprintf
          "warning: forge.toml requires march %s, but no toolchain is pinned or \
           active; cannot verify it (using `march` on PATH)\n%!" req;
        Ok ()
      | None, _ -> Ok ()
    with
    | Error e -> Error e
    | Ok () ->
    (* Auto-install the pinned/global toolchain if it isn't present yet. *)
    match Toolchain.ensure_installed () with
    | Error e -> Error e
    | Ok () ->
    (* Option B: warn (never override) if forge.lock recorded a different
       toolchain than the one resolved for this build. *)
    (let lock = Filename.concat proj.Project.root "forge.lock" in
     match Toolchain.toolchain_drift
             ~locked:(Resolver_lockfile.read_toolchain lock)
             ~resolved:(Toolchain.resolve_version ()) with
     | Some w -> Printf.eprintf "%s\n%!" w
     | None   -> ());
    let mode = if release then "release" else "debug" in
    let build_dir =
      let base = Filename.concat proj.Project.root
        (Filename.concat ".march" "build") in
      let base = if target_subdir = "" then base else Filename.concat base target_subdir in
      Filename.concat base mode
    in
    Project.mkdir_p build_dir;
    let lib_dir = Filename.concat proj.Project.root "lib" in
    let src_dir = Filename.concat proj.Project.root "src" in
    (* Run preprocessors on src/ and lib/ *)
    let gen_dir = Filename.concat proj.Project.root ".forge/generated" in
    let _pp_count = run_preprocessors ~proj ~src_dir ~gen_dir in
    let _pp_count2 = run_preprocessors ~proj ~src_dir:lib_dir ~gen_dir in
    let gen_files =
      if Sys.file_exists gen_dir then find_march_files gen_dir else []
    in
    let files = find_march_files lib_dir @ gen_files in
    let has_entry = proj.Project.project_type <> Project.Lib
                    && Result.is_ok (Project.entry ~js:(match target with Some ("js" | "javascript") -> true | _ -> false) proj) in
    if files = [] && not has_entry then
      Error (Printf.sprintf "no .march files found in %s" lib_dir)
    else begin
      let js = match target with Some ("js" | "javascript") -> true | _ -> false in
      let entry_found = proj.Project.project_type = Project.Lib || has_entry in
      let scope = build_scope ~release proj in
      (* The March program checks the dependencies when nothing between here
         and its start needs them: no FFI step, no npm packages, and no error
         about the entry, which comes after the check's. *)
      let by_program = March_program.locate () <> None && not (needs_ffi proj) && not js && entry_found in
      let deps =
        if by_program then March_program.Unchecked (fun () -> deps_preflight ~scope proj)
        else March_program.Checked in
      match (if by_program then Ok () else deps_preflight ~scope proj) with
      | Error e -> Error e
      | Ok () ->
      (* Reads the dependencies, so not before they are checked. *)
      let lazy_env = lazy (lib_path_env ~release proj) in
      if not by_program then ignore (Lazy.force lazy_env);
      let do_islands () =
        let lib_path_env = Lazy.force lazy_env in
        let islands_dir = Filename.concat proj.Project.root "islands" in
        let (built, total) = build_islands ~lib_path_env ~islands_dir ~release lib_dir in
        if total > 0 then
          Printf.printf "Islands: %d/%d compiled to %s\n%!" built total islands_dir
      in
      (* From here the March program does the work when there is one
         (forge/march/cmd_build.march), with the flags worked out here. *)
      let handed ~flags =
        March_program.run_result ~deps
          ([ "build" ] @ (if release then [ "--release" ] else [])
           @ (if hot_reload then [ "--hot-reload" ] else [])
           @ (if dump_phases then [ "--dump-phases" ] else [])
           @ (match target with Some t -> [ "--target"; t ] | None -> [])
           @ (if output_suffix = "" then [] else [ "--suffix"; output_suffix ])
           @ (if flags = "" then [] else [ "--flags"; flags ])
           @ [ "--started"; Printf.sprintf "%.0f" (t0 *. 1000.) ])
      in
      match proj.Project.project_type with
      | Project.Lib ->
        (match handed ~flags:"" with
        | Some (Error e) -> Error e
        | Some (Ok ()) -> Ok (Printf.sprintf "checked %d file(s) in %s" (List.length files) lib_dir)
        | None when by_program -> Error program_gone
        | None ->
        let lib_path_env = Lazy.force lazy_env in
        let cache_dir = Filename.concat proj.Project.root (Filename.concat ".forge" "check-cache") in
        let (failed, errors, warnings) = check_all ~library:true ~lib_path_env ~cache_dir files in
        print_build_summary ~t0 ~errors ~warnings;
        if failed > 0 then
          Error "typecheck failed"
        else begin
          do_islands ();
          Ok (Printf.sprintf "checked %d file(s) in %s" (List.length files) lib_dir)
        end)
      | Project.App | Project.Tool ->
        match Project.entry ~js:(match target with Some ("js" | "javascript") -> true | _ -> false) proj with
        | Error e -> Error e
        | Ok entry_path ->
        (* Check every other lib/ file so that orphan modules (not imported
           by the entry, so never seen by the compile) don't silently rot.
           It runs alongside the compile (below); a failure is reported as
           "typecheck failed" and stops the compile. *)
        let orphan_files =
          let abs_entry = try Unix.realpath entry_path with _ -> entry_path in
          List.filter (fun f ->
            let abs_f = try Unix.realpath f with _ -> f in
            abs_f <> abs_entry
          ) files
        in
        let cache_dir = Filename.concat proj.Project.root (Filename.concat ".forge" "check-cache") in
        let check () = check_all ~lib_path_env:(Lazy.force lazy_env) ~cache_dir orphan_files in
        let check_failed (orphan_failed, te, tw) =
          if orphan_failed > 0 then begin
            print_build_summary ~t0 ~errors:te ~warnings:tw;
            true
          end else false
        in
        let output =
          Filename.concat build_dir (proj.Project.name ^ output_suffix ^ output_ext target) in
        (* The steps that must succeed before the compile can start.  When one
           fails, the check still runs first, as it always did, so a broken
           orphan is still reported ahead of an FFI or npm error. *)
        let compile_setup =
          (* FFI shim flags: [[ffi]] C sources/links plus, if declared, a built
             [[ffi.rust]] staticlib archive (shared with [forge test]). *)
          match ffi_flags_full ?target ~release proj with
          | Error msg -> Error msg
          | Ok ffi_flags ->
          (* Install npm packages declared in [js_deps] before JS compilation. *)
          let npm_result = match target with
            | Some ("js" | "javascript") ->
              ensure_js_deps ~root:proj.Project.root proj
            | _ -> Ok ()
          in
          match npm_result with
          | Error e -> Error e
          | Ok () -> Ok ffi_flags
        in
        match compile_setup with
        | Error e ->
          let r = check () in
          if check_failed r then Error "typecheck failed" else Error e
        | Ok ffi_flags ->
          let hcr =
            if hot_reload then hcr_of proj else None
          in
          let protocol_flags =
            match protocol_flags_override with
            | Some f -> f
            | None -> protocol_flags ~root:proj.Project.root (entry_path :: files)
          in
          match handed ~flags:(ffi_flags ^ topology_flags ^ protocol_flags ^ extra_flags) with
          | Some (Error e) -> Error e
          | Some (Ok ()) -> Ok output
          | None when by_program -> Error program_gone
          | None ->
          (* The orphan check and the compile run at the same time
             (specs/progress/2026-12-02-forge-build-typechecks-twice.md): the
             compile starts in the background, writing into a private staging
             directory, while [check_all] runs.  What is printed, and in what
             order, is what the two steps printed one after the other: the
             check's diagnostics, then the compile's.  A failed check stops
             the compile and leaves the previous build output untouched. *)
          let job =
            start_compile ~lib_path_env:(Lazy.force lazy_env)
              ~ffi_flags:(ffi_flags ^ topology_flags ^ protocol_flags ^ extra_flags)
              ~output ~release ~dump_phases ?target ?hcr ~pin_main:proj.Project.pin_main
              entry_path in
          let (_, te, tw) as r = check () in
          if check_failed r then begin
            cancel_compile job;
            Error "typecheck failed"
          end else begin
            let (rc, ce, cw) = finish_compile job in
            print_build_summary ~t0 ~errors:(te + ce) ~warnings:(tw + cw);
            if rc = 0 then begin
              do_islands ();
              Ok output
            end
            else Error (Printf.sprintf "march compiler exited with code %d" rc)
          end
    end
