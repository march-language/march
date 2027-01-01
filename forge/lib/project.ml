(** Project model: load and represent forge.toml

    Ported to March as forge/march/project.march (ForgeProject), which
    forge/test/test_forge_march.ml holds equal to this module on every field.
    A change here is a change there. *)

type project_type = App | Lib | Tool

(** A project dependency.  Every dep form that can appear in any dep section. *)
type dep =
  | RegistryDep  of { version : string }
    (** { registry = "forge", version = "~> 1.0" }
        version is the raw constraint string, validated separately by Resolver_constraint. *)
  | GitTagDep    of { url : string; tag : string }
    (** { git = "...", tag = "v0.2.1" }
        Tag is parsed as semver by the resolver and participates in solving. *)
  | GitBranchDep of { url : string; branch : string }
    (** { git = "...", branch = "main" }
        Floating: locked to HEAD commit; bypasses solver. *)
  | GitRevDep    of { url : string; rev : string }
    (** { git = "...", rev = "abc123" }
        Exact pin: never moves; bypasses solver. *)
  | PathDep      of string
    (** { path = "../vault" }
        Local development dep; bypasses solver; not allowed in published packages. *)

(** A declared dependency with its grant (ocap phase 6, plan decision 13).
    [grant] is the dep's [grant = [...]] list, in `needs` syntax ([Some []]
    for [grant = []], [None] when the dep has no [grant] key), and
    [grant_line] the forge.toml line of that key (of the dep's entry when it
    has none). *)
type dep_entry = {
  source     : dep;
  grant      : string list option;
  grant_line : int;
}

(** A [patch] override: substitute a fork for a package before the solver runs. *)
type patch = {
  patch_name   : string;
  patch_source : dep;  (** always GitBranchDep, GitRevDep, GitTagDep, or PathDep *)
}

(** A task declared in [archive.task.NAME]. *)
type archive_task = {
  task_command : string;  (** e.g. "bastion.new" *)
  task_module  : string;  (** relative path, e.g. "forge/cmd_new.march" *)
}

type ffi_os = Macos | Linux

(** One [ffi] table. Sources and extra cache inputs are relative to the project root. *)
type ffi_binding = {
  ffi_os : ffi_os option;
  ffi_dependencies : string list;
  ffi_sources : string list;
  ffi_inputs : string list;
  ffi_link : string list;
}

(** A Rust staticlib crate auto-built by `forge build`.
    Declared under `[ffi.rust]` in forge.toml:
      [ffi.rust]
      crate = "native/my_binding"   # path to the Cargo project (relative to forge.toml)
      lib   = "my_binding"          # optional: [lib] name (default = basename of crate path)
    The built archive is <crate>/target/release/lib<lib>.a. *)
type ffi_rust_crate = {
  frc_path : string;  (** relative path to the Cargo project directory *)
  frc_lib  : string;  (** archive base name (without "lib" prefix and ".a" suffix) *)
}

(** A single server in a named hot-reload environment ([[hot-reload.env]]). *)
type hot_reload_env = {
  hre_name       : string;
  hre_ssh_host   : string;
  hre_socket     : string;
  hre_public_key : string option;
}

type hot_reload_config = {
  hr_socket           : string;             (** Unix socket path on the server *)
  hr_ssh_host         : string;             (** SSH target for tunnel, e.g. "root@1.2.3.4" *)
  hr_public_key       : string option;      (** base64-encoded ed25519 public key *)
  hr_envs             : hot_reload_env list; (** multi-server environments ([[hot-reload.env]]) *)
  hr_health_check_url : string option;      (** Phase 10: HTTP URL polled after each rolling step *)
  hr_strategy         : string;             (** "rolling" (default) | "simultaneous" *)
  hr_target           : string option;
  hr_module_prefix    : string option;
  hr_compact_after    : int option;
  (** DD step 10b: [forge deploy] rebuilds a build's base image when a
      node's persisted patch stack (COMPACT) is longer than this. *)
}

type project = {
  name          : string;
  version       : string;
  project_type  : project_type;
  description   : string;
  author        : string;
  root          : string;
  entrypoint    : string option;
  js_entrypoint : string option;
  (** [package] js_entrypoint: the entry file for [--target js] builds. *)
  march_req     : string option;  (** optional `march = "~> X.Y"` toolchain constraint *)
  license       : string option;  (** SPDX license id, e.g. "MIT" *)
  repository    : string option;  (** source repository URL *)
  homepage      : string option;  (** project homepage URL *)
  pin_main      : bool;
  (** [package] pin_main = true: compile with `march --pin-main`, so the
      binary runs `main` on the process main thread (scheduler 0) without
      needing MARCH_PIN_MAIN=1 in the environment -- Cocoa/GLFW windows must
      be created there. Default false. *)
  deps          : (string * dep) list;
  dev_deps      : (string * dep) list;  (** dev + test — don't ship *)
  dev_only_deps : (string * dep) list;  (** dev only — not available in test *)
  test_deps     : (string * dep) list;  (** test only — not available in dev *)
  patches       : patch list;
  archive_tasks : archive_task list;
  archive_deps  : (string * dep) list;
  preprocessors : (string * string) list;
  ffi_bindings  : ffi_binding list;
  (** [ffi] / [[ffi]] C sources and link flags, in declaration order. *)
  ffi_rust      : ffi_rust_crate list;
  (** [ffi.rust] / [[ffi.rust]]: Rust staticlib crates auto-built by forge
      build, in declaration order *)
  js_deps       : (string * string) list;  (** [js_deps] name = "version": npm packages for JS target builds *)
  hot_reload    : hot_reload_config option;  (** [hot-reload] section (Phase 4) *)
  refine_rlimit : int option;
  (** [refine] rlimit = N: the per-query z3 resource limit, for a project with a
      known-hard proof.  Passed to every [march] forge runs, as
      [MARCH_REFINE_RLIMIT] in {!Cmd_build.lib_path_env}.  It is part of the
      refinement cache keys, so changing it never replays an old verdict. *)
  dep_entries   : (string * dep_entry) list;
  (** Every dep of [deps], [dev-deps], [dev-only-deps] and [test-deps] (inline
      and [[deps.X]] forms), in that order, with its grant.  The four
      [(string * dep) list] fields above stay the source of truth for
      resolution; this one adds the grants ({!grant_of}). *)
  contracts_no_alloc : string list;
  (** [contracts] no_alloc = ["Dsp.*", "Audio.mix"]: module/function globs that
      `forge fix --contracts` treats as in scope even without in-place reuse.
      See lib/tir/alloc_contract.ml's generation scope. *)
}

let project_type_of_string = function
  | "app"      -> App
  | "lib"      -> Lib
  | "tool"     -> Tool
  | s          -> failwith (Printf.sprintf "unknown project type '%s'" s)

let project_type_to_string = function
  | App     -> "app"
  | Lib     -> "lib"
  | Tool    -> "tool"

let read_file path =
  let ic = open_in path in
  let n = in_channel_length ic in
  let buf = Bytes.create n in
  really_input ic buf 0 n;
  close_in ic;
  Bytes.to_string buf

(** Search current directory and parents for forge.toml. *)
let find_forge_toml () =
  let rec search dir =
    let candidate = Filename.concat dir "forge.toml" in
    if Sys.file_exists candidate then Some dir
    else
      let parent = Filename.dirname dir in
      if parent = dir then None
      else search parent
  in
  search (Sys.getcwd ())

(** A dep's [grant] value: a list of strings, each one `needs` entry.  A
    tab, newline or carriage return inside an entry is rejected, since the
    grants file forge writes for the compiler is tab-separated and
    line-based.  [Failure "forge.toml:<line>: ..."] otherwise. *)
let parse_grant ~dep_name ~line (v : Toml.value) : string list =
  let bad why =
    failwith (Printf.sprintf "forge.toml:%d: the `grant` of dependency '%s' %s" line dep_name why)
  in
  match v with
  | Toml.Array items ->
    List.map (function
        | Toml.Str s ->
          if String.exists (fun c -> c = '\t' || c = '\n' || c = '\r') s then
            bad "holds a tab or a line break in one of its entries"
          else String.trim s
        | _ -> bad "must be a list of strings in `needs` syntax, e.g. ['IO.Console']")
      items
  | _ -> bad "must be a list of strings in `needs` syntax, e.g. ['IO.Console']"

(** Parse a single dep inline-table into a [dep] value.

    Precedence for git deps:
      - `tag` key → GitTagDep
      - `branch` key → GitBranchDep
      - `rev` key → GitRevDep
      - no qualifier → GitBranchDep with branch="main" (backward-compat) *)
let parse_dep_table tbl =
  let git_url  = Toml.get_string tbl "git" in
  let path     = Toml.get_string tbl "path" in
  let registry = Toml.get_string tbl "registry" in
  let version  = Toml.get_string tbl "version" in
  let tag      = Toml.get_string tbl "tag" in
  let branch   = Toml.get_string tbl "branch" in
  let rev      = Toml.get_string tbl "rev" in
  match registry, git_url, path with
  | Some _, _, _ ->
    let ver = Option.value ~default:"*" version in
    Some (RegistryDep { version = ver })
  | None, None, None when version <> None ->
    (* Table with a `version` key but no `git`/`path`/`registry` qualifier:
       treat as a registry dep (the registry is implicit — one registry per
       forge install, configured via FORGE_REGISTRY / default forgepm.org). *)
    Some (RegistryDep { version = Option.get version })
  | None, Some url, _ ->
    (match tag, branch, rev with
     | Some t, _, _ -> Some (GitTagDep    { url; tag = t })
     | _, Some b, _ -> Some (GitBranchDep { url; branch = b })
     | _, _, Some r -> Some (GitRevDep    { url; rev = r })
     | None, None, None ->
       (* No qualifier: treat as branch dep on "main" for backward compatibility *)
       Some (GitBranchDep { url; branch = "main" }))
  | None, None, Some p ->
    Some (PathDep p)
  | None, None, None ->
    None

(** Parse deps from a [deps] or [dev-deps] section. *)
let parse_deps_section dep_pairs =
  List.filter_map (fun (dep_name, v) ->
      match v with
      | Toml.InlineTable tbl ->
        (match parse_dep_table tbl with
         | Some dep -> Some (dep_name, dep)
         | None     -> None)
      | Toml.Str version ->
        (* Bare-string shorthand `name = "0.2.1"` is a registry dep with that
           version constraint — the most common declaration form. *)
        Some (dep_name, RegistryDep { version })
      | Toml.Array _ | Toml.Bool _ -> None
    ) dep_pairs

(** Parse deps from dot-sections like [deps.depot] and [dev-deps.name]. *)
let parse_section_deps prefix doc =
  let plen = String.length prefix in
  List.filter_map (fun (sec_name, pairs) ->
      if String.length sec_name > plen + 1 &&
         String.sub sec_name 0 (plen + 1) = (prefix ^ ".")
      then begin
        let dep_name = String.sub sec_name (plen + 1)
            (String.length sec_name - plen - 1) in
        match parse_dep_table pairs with
        | Some dep -> Some (dep_name, dep)
        | None     -> None
      end else None
    ) doc.Toml.sections

(** Every dep of the [prefix] section (inline form, then [[prefix.X]]
    sections) with its grant and line, from the located document.  Deps that
    [parse_deps_section] / [parse_section_deps] skip are skipped here too. *)
let parse_dep_entries prefix (doc : Toml.document) : (string * dep_entry) list =
  let inline =
    match Toml.get_section_at doc prefix with
    | None -> []
    | Some ls ->
      List.filter_map (fun (dep_name, v, line) ->
          match v with
          | Toml.InlineTable tbl ->
            (match parse_dep_table tbl with
             | None -> None
             | Some source ->
               let grant =
                 Option.map (parse_grant ~dep_name ~line) (List.assoc_opt "grant" tbl) in
               Some (dep_name, { source; grant; grant_line = line }))
          | Toml.Str version ->
            Some (dep_name, { source = RegistryDep { version }; grant = None; grant_line = line })
          | Toml.Array _ | Toml.Bool _ -> None)
        ls.Toml.sec_pairs
  in
  let plen = String.length prefix in
  let sections =
    List.filter_map (fun (ls : Toml.located_section) ->
        let sec_name = ls.Toml.sec_name in
        if String.length sec_name > plen + 1
        && String.sub sec_name 0 (plen + 1) = prefix ^ "."
        then begin
          let dep_name = String.sub sec_name (plen + 1) (String.length sec_name - plen - 1) in
          let pairs = List.map (fun (k, v, _) -> (k, v)) ls.Toml.sec_pairs in
          match parse_dep_table pairs with
          | None -> None
          | Some source ->
            (match Toml.find_at ls "grant" with
             | Some (v, line) ->
               Some (dep_name,
                     { source; grant = Some (parse_grant ~dep_name ~line v); grant_line = line })
             | None -> Some (dep_name, { source; grant = None; grant_line = ls.Toml.sec_line }))
        end
        else None)
      doc.Toml.located
  in
  inline @ sections

(** The grant the project's own forge.toml gives dependency [name] and the
    line it is written on, or [None] (no grant: the dep is limited only by
    its own `needs` and its callers' authority).  The first declaration of
    [name] wins, in [dep_entries] order. *)
let grant_of (proj : project) name : (string list * int) option =
  match List.assoc_opt name proj.dep_entries with
  | Some { grant = Some g; grant_line; _ } -> Some (g, grant_line)
  | _ -> None

(** A dependency declared more than once (inline and as [deps.X], or in two
    sections) with different grants, as
    [forge.toml:<line>: dependency 'x' is declared again ...]; [grant_of]
    reads the first declaration, so the other would be silently dropped.
    Checked where the grants are applied (the root project, plan Q1), so a
    dependency's own manifest is never refused for it. *)
let grant_conflict (proj : project) : string option =
  List.find_map (fun (name, (e : dep_entry)) ->
      match List.find_opt (fun (n, (e' : dep_entry)) -> n = name && e'.grant <> e.grant)
              proj.dep_entries with
      | Some (_, e') ->
        let a, b = if e.grant_line <= e'.grant_line then e, e' else e', e in
        Some (Printf.sprintf
                "forge.toml:%d: dependency '%s' is declared again with a different grant \
                 (first declared at line %d); give every declaration the same grant"
                b.grant_line name a.grant_line)
      | None -> None)
    proj.dep_entries

(** Parse [archive.task.NAME] sections into archive_task list. *)
let parse_archive_tasks doc =
  let prefix = "archive.task." in
  let plen = String.length prefix in
  List.filter_map (fun (sec_name, pairs) ->
      if String.length sec_name > plen &&
         String.sub sec_name 0 plen = prefix
      then begin
        let command = Toml.get_string pairs "command" in
        let module_ = Toml.get_string pairs "module" in
        match command, module_ with
        | Some task_command, Some task_module ->
          Some { task_command; task_module }
        | _ -> None
      end else None
    ) doc.Toml.sections

(** Parse [patch.NAME] sections. *)
let parse_patches doc =
  List.filter_map (fun (sec_name, pairs) ->
      let prefix = "patch." in
      let plen = String.length prefix in
      if String.length sec_name > plen &&
         String.sub sec_name 0 plen = prefix
      then begin
        let pkg_name = String.sub sec_name plen (String.length sec_name - plen) in
        match parse_dep_table pairs with
        | Some source -> Some { patch_name = pkg_name; patch_source = source }
        | None        -> None
      end else None
    ) doc.Toml.sections

(* ── Unknown keys ─────────────────────────────────────────────────────
   Every key [load_from] reads, per section it owns. A key outside these is a
   misspelling or a key this forge does not understand; both used to be
   silent no-ops. Unknown keys WARN rather than fail: an error would break
   every existing project with a stray key at once. Sections whose keys are
   names ([deps], [preprocessors], ...) are not checked. *)
let dep_table_keys = [ "git"; "path"; "registry"; "version"; "tag"; "branch"; "rev" ]

(* A dependency section can also carry its grant (ocap phase 6); a [patch]
   or archive dep cannot. *)
let dep_section_keys = "grant" :: dep_table_keys

let package_keys =
  [ "name"; "version"; "type"; "description"; "author"; "entrypoint"; "js_entrypoint"; "march";
    "license"; "repository"; "homepage"; "pin_main" ]

let known_keys_of_section (name : string) : string list option =
  let has_prefix p =
    String.length name > String.length p
    && String.sub name 0 (String.length p) = p
  in
  match name with
  | "package" | "project" -> Some package_keys
  | "ffi" -> Some [ "os"; "dependencies"; "sources"; "inputs"; "link" ]
  | "ffi.rust" -> Some [ "crate"; "lib" ]
  | "hot-reload" ->
    Some [ "socket"; "ssh_host"; "public_key"; "health_check_url"; "strategy";
           "target"; "module_prefix"; "compact_after" ]
  | "hot-reload.env" -> Some [ "name"; "ssh_host"; "socket"; "public_key" ]
  | "contracts" -> Some [ "no_alloc" ]
  | "refine" -> Some [ "rlimit" ]
  | _ when has_prefix "archive.task." -> Some [ "command"; "module"; "doc"; "compile" ]
  | _ when has_prefix "patch." -> Some dep_table_keys
  | _ when List.exists has_prefix [ "deps."; "dev-deps."; "dev-only-deps."; "test-deps." ] ->
    Some dep_section_keys
  | _ when has_prefix "archive-deps." -> Some dep_table_keys
  | _ -> None

(** Unknown-key warnings for a parsed forge.toml, as
    [forge.toml:<line>: warning: unknown key '<k>' in [<section>]]. *)
let unknown_key_warnings (doc : Toml.document) : string list =
  let seen = Hashtbl.create 8 in
  List.concat_map (fun (ls : Toml.located_section) ->
      if Hashtbl.mem seen ls.Toml.sec_name then []
      else begin
        Hashtbl.replace seen ls.Toml.sec_name ();
        match known_keys_of_section ls.Toml.sec_name with
        | None -> []
        | Some known ->
          List.map (fun (k, line) ->
              Printf.sprintf "forge.toml:%d: warning: unknown key '%s' in [%s]"
                line k ls.Toml.sec_name)
            (Toml.check_keys ~section:ls.Toml.sec_name ~known doc)
      end)
    doc.Toml.located

(** Where warnings go. A ref so tests can capture them. *)
let warning_sink : (string -> unit) ref = ref prerr_endline

(* One warning per (file, line, text) per process: several commands load the
   same forge.toml more than once. *)
let warned : (string, unit) Hashtbl.t = Hashtbl.create 8

(** The manifests whose unknown-key warnings this process has printed.  The
    March program is given these, so it does not print them again
    ([March_program]). *)
let warned_paths () : string list =
  Hashtbl.fold
    (fun key () acc ->
      match String.index_opt key '\000' with
      | Some i -> String.sub key 0 i :: acc
      | None -> acc)
    warned []
  |> List.sort_uniq compare

(** The March program has printed these warnings, two lines for each: the
    manifest's path and the warning.  They are not printed again. *)
let rec mark_warned : string list -> unit = function
  | path :: warning :: rest -> Hashtbl.replace warned (path ^ "\000" ^ warning) (); mark_warned rest
  | _ -> ()

(** [f ()] without the warnings about the manifests it reads; whoever reads
    them next for their own sake gives them. *)
let quietly f =
  let before = Hashtbl.copy warned and sink = !warning_sink in
  warning_sink := ignore;
  Fun.protect f ~finally:(fun () ->
      warning_sink := sink;
      Hashtbl.reset warned;
      Hashtbl.replace_seq warned (Hashtbl.to_seq before))

let load_from root =
  let path = Filename.concat root "forge.toml" in
  let text = read_file path in
  let doc =
    match Toml.parse_located text with
    | Ok doc -> doc
    | Error (line, msg) ->
      raise (Toml.Parse_error (Printf.sprintf "forge.toml:%d: %s" line msg))
  in
  List.iter (fun w ->
      let key = path ^ "\000" ^ w in
      if not (Hashtbl.mem warned key) then begin
        Hashtbl.replace warned key ();
        !warning_sink w
      end)
    (unknown_key_warnings doc);
  (* Support both [package] and [project] section names *)
  let pkg =
    let p = Toml.get_section doc "package" in
    if p <> [] then p else Toml.get_section doc "project"
  in
  let name        = Option.value ~default:"unknown" (Toml.get_string pkg "name") in
  let version     = Option.value ~default:"0.1.0"  (Toml.get_string pkg "version") in
  let type_str    = Option.value ~default:"app"    (Toml.get_string pkg "type") in
  let description = Option.value ~default:""       (Toml.get_string pkg "description") in
  let author      = Option.value ~default:""       (Toml.get_string pkg "author") in
  let entrypoint  = Toml.get_string pkg "entrypoint" in
  let js_entrypoint = Toml.get_string pkg "js_entrypoint" in
  let march_req   = Toml.get_string pkg "march" in
  let license     = Toml.get_string pkg "license" in
  let repository  = Toml.get_string pkg "repository" in
  let homepage    = Toml.get_string pkg "homepage" in
  (* A non-boolean pin_main is an error rather than a silent "off": a GUI app
     that quietly did not pin fails as a window that never appears, with no
     diagnostic anywhere. *)
  let pin_main =
    match List.assoc_opt "pin_main" pkg with
    | None -> false
    | Some (Toml.Bool b) -> b
    | Some _ ->
      failwith "forge.toml: [package] pin_main must be true or false (unquoted)"
  in
  (* [deps] inline + section forms *)
  let inline_deps   = parse_deps_section (Toml.get_section doc "deps") in
  let section_deps  = parse_section_deps "deps" doc in
  let deps = inline_deps @ section_deps in
  (* [dev-deps] inline + section forms — available in dev + test, don't ship *)
  let inline_devdeps  = parse_deps_section (Toml.get_section doc "dev-deps") in
  let section_devdeps = parse_section_deps "dev-deps" doc in
  let dev_deps = inline_devdeps @ section_devdeps in
  (* [dev-only-deps] inline + section forms — dev only, not available in test *)
  let inline_devonly  = parse_deps_section (Toml.get_section doc "dev-only-deps") in
  let section_devonly = parse_section_deps "dev-only-deps" doc in
  let dev_only_deps = inline_devonly @ section_devonly in
  (* [test-deps] inline + section forms — test only, not available in dev *)
  let inline_testdeps  = parse_deps_section (Toml.get_section doc "test-deps") in
  let section_testdeps = parse_section_deps "test-deps" doc in
  let test_deps = inline_testdeps @ section_testdeps in
  let dep_entries =
    List.concat_map (fun prefix -> parse_dep_entries prefix doc)
      [ "deps"; "dev-deps"; "dev-only-deps"; "test-deps" ]
  in
  (* [patch.NAME] sections *)
  let patches = parse_patches doc in
  (* [archive.task.NAME] sections *)
  let archive_tasks = parse_archive_tasks doc in
  (* [archive-deps] inline + section forms *)
  let inline_archdeps  = parse_deps_section (Toml.get_section doc "archive-deps") in
  let section_archdeps = parse_section_deps "archive-deps" doc in
  let archive_deps = inline_archdeps @ section_archdeps in
  (* [preprocessors] section: extension → command mappings *)
  let preprocessors =
    List.filter_map (fun (k, v) ->
      match v with
      | Toml.Str cmd -> Some (k, cmd)
      | _ -> None
    ) (Toml.get_section doc "preprocessors")
  in
  let ffi_bindings =
    Toml.get_all_sections_at doc "ffi"
    |> List.map (fun table ->
      let ffi_os =
        match Toml.find_at table "os" with
        | None -> None
        | Some (Toml.Str "macos", _) -> Some Macos
        | Some (Toml.Str "linux", _) -> Some Linux
        | Some (_, line) ->
          failwith (Printf.sprintf "forge.toml:%d: [ffi] os must be \"macos\" or \"linux\"" line)
      in
      let strings key =
        match Toml.get_string_list_at table key with
        | Some (values, _) -> values
        | None -> []
      in
      let ffi_dependencies =
        match Toml.find_at table "dependencies" with
        | None -> []
        | Some (Toml.Array items, _)
            when List.for_all (function Toml.Str name -> name <> "" | _ -> false) items ->
          strings "dependencies"
        | Some (_, line) ->
          failwith (Printf.sprintf
            "forge.toml:%d: [ffi] dependencies must be an array of package names" line)
      in
      let ffi_inputs =
        match Toml.find_at table "inputs" with
        | None -> []
        | Some (Toml.Array items, _)
            when List.for_all (function Toml.Str path -> path <> "" | _ -> false) items ->
          strings "inputs"
        | Some (_, line) ->
          failwith (Printf.sprintf
            "forge.toml:%d: [ffi] inputs must be an array of file paths" line)
      in
      { ffi_os; ffi_dependencies; ffi_sources = strings "sources"; ffi_inputs;
        ffi_link = strings "link" })
  in
  (* [ffi.rust] / [[ffi.rust]]: Rust staticlib crates auto-built by forge
     build. Each archive is at <crate>/target/release/lib<lib>.a.
     `lib` defaults to the basename of the crate path if omitted. *)
  let ffi_rust =
    List.filter_map (fun rust_sec ->
        match Toml.get_string rust_sec "crate" with
        | None -> None
        | Some crate_path ->
          let lib_name = Option.value ~default:(Filename.basename crate_path)
              (Toml.get_string rust_sec "lib") in
          Some { frc_path = crate_path; frc_lib = lib_name })
      (Toml.get_all_sections doc "ffi.rust")
  in
  (* [js_deps] section: npm package dependencies for --target js builds *)
  let js_deps =
    List.filter_map (fun (k, v) ->
      match v with
      | Toml.Str ver -> Some (k, ver)
      | _ -> None
    ) (Toml.get_section doc "js_deps")
  in
  (* [hot-reload] section: forge deploy hot configuration (Phase 4/7) *)
  let hot_reload =
    let hr = Toml.get_section doc "hot-reload" in
    (* [[hot-reload.env]] entries: multi-server environments (Phase 7) *)
    let hr_envs =
      List.filter_map (fun env_pairs ->
        let ssh_host = Option.value ~default:"" (Toml.get_string env_pairs "ssh_host") in
        if ssh_host = "" then None
        else begin
          let name       = Option.value ~default:"" (Toml.get_string env_pairs "name") in
          let socket     = Option.value ~default:"/tmp/march_hcr.sock"
                             (Toml.get_string env_pairs "socket") in
          let public_key = Toml.get_string env_pairs "public_key" in
          Some { hre_name = name; hre_ssh_host = ssh_host;
                 hre_socket = socket; hre_public_key = public_key }
        end
      ) (Toml.get_all_sections doc "hot-reload.env")
    in
    if hr = [] && hr_envs = [] then None
    else begin
      let socket           = Option.value ~default:"/tmp/march_hcr.sock" (Toml.get_string hr "socket") in
      let ssh_host         = Option.value ~default:""                    (Toml.get_string hr "ssh_host") in
      let public_key       = Toml.get_string hr "public_key" in
      let hr_health_check_url = Toml.get_string hr "health_check_url" in
      let hr_strategy      = Option.value ~default:"rolling"             (Toml.get_string hr "strategy") in
      let hr_target        = Toml.get_string hr "target" in
      let hr_module_prefix = Toml.get_string hr "module_prefix" in
      let hr_compact_after = Option.bind (Toml.get_string hr "compact_after") int_of_string_opt in
      Some { hr_socket = socket; hr_ssh_host = ssh_host;
             hr_public_key = public_key; hr_envs;
             hr_health_check_url; hr_strategy; hr_target; hr_module_prefix; hr_compact_after }
    end
  in
  let contracts_no_alloc =
    Toml.get_string_list (Toml.get_section doc "contracts") "no_alloc" in
  let refine_rlimit =
    match Toml.get_string (Toml.get_section doc "refine") "rlimit" with
    | None -> None
    | Some s -> (
      match int_of_string_opt (String.trim s) with
      | Some n when n > 0 -> Some n
      | _ -> failwith "forge.toml: [refine] rlimit must be a positive integer")
  in
  { name; version; project_type = project_type_of_string type_str;
    description; author; root; entrypoint; js_entrypoint; march_req; license; repository; homepage;
    pin_main; deps; dev_deps; dev_only_deps; test_deps; dep_entries; patches; archive_tasks; archive_deps;
    preprocessors; ffi_bindings; ffi_rust; js_deps; hot_reload;
    refine_rlimit; contracts_no_alloc }

(** The project's entry file: [package] entrypoint when set, else the first
    of lib/<name>.march and src/<name>.march that exists. Every command that
    needs the entry calls this, so `forge build` and `forge deploy hot` can no
    longer disagree about which file it is (they did: build/check/run used
    lib/, the hot-deploy paths src/).  With [~js:true] (a [--target js]
    build), [package] js_entrypoint wins when it is set. *)
let entry ?(js = false) (proj : project) : (string, string) result =
  let chosen = match proj.js_entrypoint with
    | Some ep when js -> Some (ep, "js_entrypoint")
    | _ -> Option.map (fun ep -> (ep, "entrypoint")) proj.entrypoint in
  match chosen with
  | Some (ep, key) ->
    let p = Filename.concat proj.root ep in
    if Sys.file_exists p then Ok p
    else
      Error (Printf.sprintf
               "entry point not found: %s (set by [package] %s in forge.toml)" p key)
  | None ->
    let candidates =
      List.map (fun dir ->
          Filename.concat (Filename.concat proj.root dir) (proj.name ^ ".march"))
        [ "lib"; "src" ]
    in
    match List.find_opt Sys.file_exists candidates with
    | Some p -> Ok p
    | None ->
      Error (Printf.sprintf
               "no entry file: expected %s (set [package] entrypoint in forge.toml \
                to use another file)"
               (String.concat " or " candidates))

let load_from_dir dir =
  try Ok (load_from dir)
  with
  | Sys_error msg -> Error msg
  | Failure msg   -> Error msg
  | Toml.Parse_error msg -> Error msg

(** Distinguish an absent manifest from an invalid project. *)
let load_optional () =
  match find_forge_toml () with
  | None -> Ok None
  | Some root -> Result.map Option.some (load_from_dir root)

let load () =
  match load_optional () with
  | Ok (Some proj) -> Ok proj
  | Ok None -> Error "no forge.toml found in current directory or any parent"
  | Error _ as e -> e

(** Read a project's forge.lock into a [name -> coordinate] table: the commit
    for a git dep, the exact resolved version for a registry dep. This is the
    only way a consumer can find a version-keyed cache directory without
    re-resolving, and it is why the lockfile is read at build time at all —
    before 2026-09-12 nothing read it except [read_toolchain].

    A path dep contributes no coordinate (it is never cached). A malformed or
    absent lockfile yields an empty table, and the locators below then fall
    back as described there. *)
let dep_coords ~project_root : (string, string) Hashtbl.t =
  let tbl = Hashtbl.create 16 in
  let lock = Filename.concat project_root "forge.lock" in
  (match Resolver_lockfile.read lock with
   | Error _ -> ()
   | Ok (entries, _) ->
     List.iter (fun (e : Resolver_lockfile.entry) ->
         let coord = match e.Resolver_lockfile.commit with
           | Some c -> Some c                     (* git: commit *)
           | None ->
             (* registry: the exact version. A path dep has neither, and a
                `pending:` hash means the dep was never actually installed. *)
             if e.Resolver_lockfile.source = "registry:forge"
             then e.Resolver_lockfile.version else None
         in
         match coord with
         | Some c when c <> "" -> Hashtbl.replace tbl e.Resolver_lockfile.name c
         | _ -> ())
       entries);
  tbl

(** The cache directory holding dep [dep_name], under the version-aware layout
    [~/.march/cas/deps/<name>/<coord>].

    Resolution order, and why each step exists:
    1. [coords] names the coordinate (from forge.lock) and that directory
       exists — the normal path.
    2. [deps/<name>] is itself a package (it has lib/ or forge.toml) — a
       pre-2026-09-12 flat install that `forge deps` has not migrated yet.
       Keeps a build working across the upgrade.
    3. [deps/<name>] is a container with exactly ONE coordinate inside — no
       lockfile entry, but no ambiguity either, so use it.
    4. Otherwise [None]. In particular a container with SEVERAL coordinates and
       no lockfile entry is ambiguous, and guessing which version a project
       wanted is exactly the mistake this layout exists to prevent.

    Under offline mode ([Net_gate.is_offline]) only step 1 applies: a dep is
    resolved from forge.lock or not at all (design §3.2, §3.5). Picking the
    one cached version of a dep the lockfile does not name is choosing a
    version, which offline mode never does even when the choice looks
    unambiguous. *)
let dep_cache_dir ?coords ?(strict_locked=false) dep_name =
  match Sys.getenv_opt "HOME" with
  | None -> None
  | Some home ->
    let base =
      Filename.concat home
        (Filename.concat ".march"
           (Filename.concat "cas" (Filename.concat "deps" dep_name)))
    in
    let locked_coord = Option.bind coords (fun locked -> Hashtbl.find_opt locked dep_name) in
    let coord_dir = Option.bind locked_coord (fun coord ->
      let dir = Filename.concat base coord in
      if Sys.file_exists dir then Some dir else None)
    in
    (match coord_dir with
     | Some d -> Some d
     | None when Net_gate.is_offline () || (strict_locked && Option.is_some locked_coord) -> None
     | None ->
       if not (Sys.file_exists base) then None
       else if Sys.file_exists (Filename.concat base "lib")
            || Sys.file_exists (Filename.concat base "forge.toml") then
         Some base                                   (* legacy flat install *)
       else
         match (try Array.to_list (Sys.readdir base) with Sys_error _ -> []) with
         | [ only ] ->
           let d = Filename.concat base only in
           if Sys.is_directory d then Some d else None
         | _ -> None)

(** The lib directory of a dep installed in the CAS (or the dep root when it
    has no lib/), or [None] if [forge deps] has not installed it yet. *)
let git_dep_lib_path ?coords dep_name =
  match dep_cache_dir ?coords dep_name with
  | None -> None
  | Some dep_dir ->
    let lib_dir = Filename.concat dep_dir "lib" in
    if Sys.file_exists lib_dir then Some lib_dir
    else Some dep_dir

(** Resolve the root directory of an already-installed dependency (a path
    dep, or a git dep's clone under the CAS), so its own forge.toml can be
    read to walk transitive dependencies.  [project_root] is the root of the
    project that DECLARED [dep] (needed to resolve a relative PathDep).
    Registry and git deps both live under [~/.march/cas/deps/<name>]. *)
let dep_root_dir ?coords ~project_root (dep_name, dep) =
  match dep with
  | PathDep rel_path ->
    Some (if Filename.is_relative rel_path
          then Filename.concat project_root rel_path
          else rel_path)
  | GitTagDep _ | GitBranchDep _ | GitRevDep _ | RegistryDep _ ->
    (* Version-aware WHERE-IS, falling back to WHERE-WOULD-IT-BE.
       [dep_cache_dir] answers only the former (it existence-checks), but this
       function's callers — `forge audit`/`licenses`/`tree` — use the result to
       report whether a dep is installed, so it must still name a location when
       nothing is installed yet. Returning [None] there would send them back to
       a project-relative path, which is the exact bug test_dep_dir.ml exists to
       prevent.

       That location must not be read as the package. The container
       deps/<name> holds every version any project uses: it has no forge.toml,
       so a walk that stopped there never saw what the package depends on, and
       a capability a new version brought in through a dependency of its own
       passed the audit. A version forge.lock names is that one or not
       installed, as for a build. *)
    (match dep_cache_dir ?coords ~strict_locked:true dep_name with
     | Some d -> Some d
     | None ->
       (match Sys.getenv_opt "HOME" with
        | None -> None
        | Some home ->
          let container =
            Filename.concat home
              (Filename.concat ".march"
                 (Filename.concat "cas" (Filename.concat "deps" dep_name))) in
          let holds_versions =
            (try Sys.readdir container <> [||] with Sys_error _ -> false)
            && not (Sys.file_exists (Filename.concat container "lib")
                    || Sys.file_exists (Filename.concat container "forge.toml")) in
          (match Option.bind coords (fun locked -> Hashtbl.find_opt locked dep_name) with
           | Some coord -> Some (Filename.concat container coord)
           | None when holds_versions -> Some (Filename.concat container "not-in-forge.lock")
           | None -> Some container)))

(** Create a directory and all its parents. *)
let mkdir_p dir =
  let _ = Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote dir)) in
  ()
