(** forge audit — what capabilities do my dependencies ask for, and did that
    change?

    A March library cannot acquire an ambient capability: everything it does to
    the outside world is declared with [needs] and checked by the compiler. That
    makes a question npm, cargo, hex and pip structurally cannot answer
    mechanically — "did this update start touching the filesystem?" — a matter
    of reading declarations rather than of heuristics, sandboxes, or trust.

    [forge audit] extracts the capability set of every (transitive) dependency
    and compares it against a recorded baseline. A dependency that previously
    needed [IO.FileRead] and now also needs [IO.FileWrite] and [IO.Network] is
    reported, and the command exits non-zero so CI can gate on it.

    {1 Why the baseline is its own file}

    The baseline lives in [forge.caps.lock], not in [forge.lock].
    [Resolver_lockfile.write] rewrites the lockfile wholesale from the entries
    dependency resolution produced, so a capability set recorded there would be
    silently erased by the next [forge deps] — the failure mode being that the
    gate stops comparing anything and reports success. A separate file is
    written only by this command and cannot be clobbered by resolution.

    {1 What this does NOT claim}

    The capability set is what a package's source *declares*. It is exactly as
    trustworthy as the compiler's enforcement of [needs] — which is to say
    strong for March code, and silent about anything reached through an
    [extern] block, whose capability is declared by the block rather than
    inferred from the C it calls. A package that grows an [extern] therefore
    shows up as [IO.Foreign], not as whatever the foreign code actually does. *)

module A = March_ast.Ast

(* ------------------------------------------------------------------ *)
(*  Capability extraction                                              *)
(* ------------------------------------------------------------------ *)

(** Every [needs] path declared anywhere in [decls], including nested modules.
    Paths are dot-joined ("IO.FileRead"), matching how the compiler and
    [forge cap] spell them. *)
let rec needs_in_decls (decls : A.decl list) : string list =
  List.concat_map
    (function
      | A.DNeeds (paths, _) ->
        (* Render the scope into the reported string: a dependency narrowed to
           IO.FileRead("/etc/app") must not audit identically to one that reads
           anywhere, and the baseline diff compares these strings. *)
        List.map
          (fun (path, scope) ->
             let p = String.concat "." (List.map (fun (n : A.name) -> n.A.txt) path) in
             match scope with None -> p | Some sc -> Printf.sprintf "%s(%s)" p sc)
          paths
      | A.DMod (_, _, inner, _) -> needs_in_decls inner
      | _ -> [])
    decls

let parse_file path : A.decl list option =
  try
    let ic = open_in path in
    let src = really_input_string ic (in_channel_length ic) in
    close_in ic;
    let lexbuf = Lexing.from_string src in
    lexbuf.Lexing.lex_curr_p <-
      { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
    let m =
      March_parser.Parse.module_of_lexbuf lexbuf
    in
    Some m.A.mod_decls
  with _ -> None

(** Recursively collect .march files, skipping the build/cache directory so a
    vendored copy of a dependency's own deps is not counted as this package's
    surface. *)
let march_files_under root =
  let acc = ref [] in
  let rec walk ancestors dir =
    match March_fswalk.Fswalk.enter ancestors dir with
    | None -> ()
    | Some ancestors ->
    match Sys.readdir dir with
    | entries ->
      Array.iter
        (fun name ->
          if name <> ".march" && name <> ".git" then begin
            let path = Filename.concat dir name in
            if Sys.is_directory path then walk ancestors path
            else if Filename.check_suffix name ".march" then acc := path :: !acc
          end)
        entries
    | exception Sys_error _ -> ()
  in
  if Sys.file_exists root && Sys.is_directory root then walk March_fswalk.Fswalk.root root;
  List.sort compare !acc

let sorted_uniq xs = List.sort_uniq compare xs

(** The capability set a package declares, across every .march file it ships.
    A file that fails to parse contributes nothing — [forge build] is where a
    broken dependency should be reported, and failing the audit for it would
    conflate "cannot read" with "asks for nothing". *)
let caps_of_dir (dir : string) : string list =
  march_files_under dir
  |> List.filter_map parse_file
  |> List.concat_map needs_in_decls
  |> sorted_uniq

(** The capability set a package's code INFERS, via `march caps`, rather than
    the set it declares.

    The two miss opposite things, which is why this is a mode rather than a
    replacement (measured, see the coverage note in [scope_note]):
    - declared misses a capability builtin called directly in a body with no
      matching [needs] — that is a warning, not an error
      (specs/todos/2026-08-03-undeclared-capability-is-only-a-warning.md);
    - inferred misses a capability reached through a stdlib or dependency
      FUNCTION rather than a builtin, because it reads each package's OWN
      closures.

    Inferred needs the package to typecheck cleanly, which declared does not,
    so it returns [Error] where [caps_of_dir] would return a partial answer.
    Callers must surface that rather than treating it as "asks for nothing". *)
let inferred_caps_of_dir ~env_prefix (dir : string) : (string list, string) result =
  match Cap_package.of_package ~root:dir ~env_prefix with
  | Ok t -> Ok t.Cap_package.caps
  | Error e -> Error e

(** What this audit does NOT cover. Printed with every report: a bare
    capability list reads as a complete account of what a dependency can do,
    and neither extraction mode is that. *)
let scope_note ~inferred =
  if inferred then
    "note: inferred from each package's own code. Does not cover capabilities
    \      reached through a stdlib or dependency function, or through FFI.
    \      `forge cap inspect <binary>` is the sound check for a built artifact."
  else
    "note: read from `needs` declarations. Does not cover a capability builtin
    \      called directly in a body without a matching `needs` (a warning, not
    \      an error), or anything reached through FFI. `forge cap inspect <binary>`
    \      is the sound check for a built artifact."

(* ------------------------------------------------------------------ *)
(*  Dependency enumeration                                             *)
(* ------------------------------------------------------------------ *)

(* Git/registry deps are installed under [~/.march/cas/deps/<name>] (see
   [Project.dep_root_dir]) — NOT under the project root. [base] is the
   directory of the project that DECLARED [dep], needed to resolve a
   relative PathDep. *)
let dep_dir ~base ~name ~dep =
  match Project.dep_root_dir ~project_root:base (name, dep) with
  | Some d -> d
  | None -> Filename.concat base name

(** Every transitive dependency paired with the capabilities it declares.
    Mirrors [Cmd_licenses.collect]'s walk so the two agree on what counts as a
    dependency. A dep whose directory is missing yields an empty set rather
    than being skipped: "not installed" and "needs nothing" must not look the
    same to a reviewer, so the caller distinguishes them via [installed]. *)
type dep_caps = {
  dc_name : string;
  dc_caps : string list;
  dc_installed : bool;
  dc_grant : string list option;
  (** The project's own forge.toml grant for this dependency (ocap phase 6),
      [None] for no grant.  The audit reports it beside the capabilities and
      forge.caps.lock records it. *)
  dc_nested_grants : (string * string list * bool) list;
  (** Grants written for this dependency in OTHER packages' forge.toml
      (granting package, grant, applied).  The build writes each as a nested
      grant (it limits this dependency's code when the granting package
      calls it), so it is applied whenever this dependency is installed. *)
}

(** What one audit run found. [deps] is every dependency whose set is known
    (in declared mode, all of them). [unanalyzable] is only ever non-empty
    with [--inferred]: each dependency whose code `march caps` could not
    analyze, with the reason. Those are deliberately NOT in [deps] with an
    empty set — "could not analyze" and "asks for nothing" must never look
    the same — so every consumer has to decide what to do with them. *)
type collected = {
  deps : dep_caps list;
  unanalyzable : (string * string) list;  (** name, reason *)
}

(* ------------------------------------------------------------------ *)
(*  Inferred-set cache                                                 *)
(* ------------------------------------------------------------------ *)

(* Each `march caps` run loads the whole stdlib plus the dependency's tree
   (minutes for a handful of real dependencies), and the answer is a pure
   function of three things, all folded into the key:
   - the dependency's own files (every .march file under its root),
   - its lib path: the exact MARCH_LIB_PATH/PATH prefix it is analyzed
     under, AND the contents of every .march file on that path — the prefix
     string alone misses a path dependency edited in place
     ([Cmd_build.check_all_cache_key] hashes the same sources),
   - the compiler ([Cap_package.compiler_identity]), so a new toolchain
     re-analyzes everything.
   Only successful analyses are cached. A failure is re-run every time, so a
   dependency that is fixed upstream, or failed for a transient reason, is
   never pinned as unanalyzable. Same shape as [Cmd_build.check_all]'s
   marker cache, which lives beside this one under .forge/. *)

let audit_cache_dir root = Filename.concat root (Filename.concat ".forge" "audit-cache")

let read_bytes path =
  let ic = open_in_bin path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s

(* Every .march file on [dir]'s MARCH_LIB_PATH that comes from another
   package: the same transitive walk and per-dep lib-path expansion
   [Cmd_build.lib_path_env] performs (dev scope, as it defaults to). The
   package's own lib/, config/ and .forge/generated are under [dir] and are
   already covered by [march_files_under dir]. *)
let lib_path_files dir =
  match Project.load_from_dir dir with
  | Error _ -> []
  | Ok dp ->
    let coords = Project.dep_coords ~project_root:dir in
    Cmd_build.collect_transitive_deps ~coords (Hashtbl.create 16)
      (dir, Cmd_build.build_scope ~release:false dp)
    |> List.concat_map (fun (root, n, d) -> Cmd_build.dep_to_lib_paths ~coords ~root (n, d))
    |> List.concat_map (fun ld ->
        match Sys.readdir ld with
        | entries ->
          Array.to_list entries
          |> List.filter (fun f -> Filename.check_suffix f ".march")
          |> List.map (Filename.concat ld)
        | exception Sys_error _ -> [])
    |> List.sort_uniq compare

let inferred_cache_key ~identity ~env_prefix ~dir =
  let buf = Buffer.create 65536 in
  let add s = Buffer.add_string buf s; Buffer.add_char buf '\x00' in
  add "forge-audit-inferred-v1";
  add identity;
  add env_prefix;
  add dir;
  let add_file f =
    add f;
    add (try read_bytes f with Sys_error _ -> "<unreadable>")
  in
  List.iter add_file (march_files_under dir);
  add "--lib-path--";
  List.iter add_file (lib_path_files dir);
  Digest.to_hex (Digest.string (Buffer.contents buf))

let cache_magic = "forge-audit-caps v1"

(* A hit is only a file that starts with [cache_magic]: an empty or
   truncated file must never read back as "no capabilities". *)
let cache_read path =
  match read_bytes path with
  | exception Sys_error _ -> None
  | s ->
    (match String.split_on_char '\n' s with
     | first :: rest when first = cache_magic ->
       Some (List.filter (fun c -> String.trim c <> "") rest)
     | _ -> None)

let cache_write path caps =
  try
    Project.mkdir_p (Filename.dirname path);
    let tmp = path ^ ".tmp" in
    let oc = open_out_bin tmp in
    output_string oc (String.concat "\n" (cache_magic :: caps) ^ "\n");
    close_out oc;
    Sys.rename tmp path
  with Sys_error _ | Unix.Unix_error _ -> ()

exception Toolchain_unusable of string

(** [only]: when given, compute the set of just these dependencies. The walk
    still goes through every dependency (it is how a transitive one is
    reached), but nothing outside [only] is parsed or run through
    `march caps`. That is what bounds `forge add`'s gate to the dependencies
    the add actually changed, instead of re-analyzing the whole graph. *)
let collect ?(inferred = false) ?only (proj : Project.project) : (collected, string) result =
  let root = proj.Project.root in
  let wanted name = match only with None -> true | Some l -> List.mem name l in
  (* Each dependency is analyzed in ITS OWN scope. Using the application's
     lib path pulls the app's sources onto MARCH_LIB_PATH, so the app's own
     type errors abort every dependency's analysis. *)
  let env_for dir =
    match Project.load_from_dir dir with
    (* ~grants:false: the dependency's own forge.toml grants apply to
       nothing (plan Q1), and nothing is written into its tree. *)
    | Ok dp -> Cmd_build.lib_path_env ~grants:false dp
    | Error _ -> ""
  in
  (* The toolchain every dependency's `march caps` resolves to: the same
     PATH prefix [Cmd_build.lib_path_env] puts in front of each command. A
     pinned toolchain that is not installed is an error here rather than a
     silent fall-through to whatever `march` is on PATH. *)
  let toolchain_prefix =
    lazy (match Toolchain.path_prefix () with
        | Ok p -> p
        | Error e -> raise (Toolchain_unusable e))
  in
  let identity =
    lazy (Cap_package.compiler_identity ~toolchain_prefix:(Lazy.force toolchain_prefix))
  in
  (* Probed once per audit, and only before the first real `march caps`:
     a fully cached run never needs it (every hit was produced by this exact
     compiler), so a hit prints exactly what a miss does. *)
  let probe =
    lazy (match Cap_package.probe_caps_support
                  ~toolchain_prefix:(Lazy.force toolchain_prefix) with
        | Ok () -> ()
        | Error e -> raise (Toolchain_unusable e))
  in
  let inferred_for dir =
    let env_prefix = env_for dir in
    let key = inferred_cache_key ~identity:(Lazy.force identity) ~env_prefix ~dir in
    let path = Filename.concat (audit_cache_dir root) (key ^ ".caps") in
    match cache_read path with
    | Some caps -> Ok caps
    | None ->
      Lazy.force probe;
      (match inferred_caps_of_dir ~env_prefix dir with
       | Ok caps -> cache_write path caps; Ok caps
       | Error e -> Error e)
  in
  let tbl : (string, dep_caps) Hashtbl.t = Hashtbl.create 32 in
  (* child -> (granting package, grant), from dependencies' own forge.toml *)
  let nested : (string, string * string list) Hashtbl.t = Hashtbl.create 8 in
  let failed : (string, string) Hashtbl.t = Hashtbl.create 8 in
  let seen : (string, unit) Hashtbl.t = Hashtbl.create 32 in
  let rec visit ~base ~name ~dep =
    if not (Hashtbl.mem seen name) then begin
      Hashtbl.replace seen name ();
      let dir = dep_dir ~base ~name ~dep in
      let installed = Sys.file_exists dir && Sys.is_directory dir in
      let caps () =
        if not installed then Ok []
        else if inferred then inferred_for dir
        else Ok (caps_of_dir dir)
      in
      (if wanted name then
         match caps () with
         | Ok caps ->
           Hashtbl.replace tbl name
             { dc_name = name; dc_caps = caps; dc_installed = installed;
               dc_grant = Option.map fst (Project.grant_of proj name);
               dc_nested_grants = [] }
         | Error e -> Hashtbl.replace failed name e);
      match Project.load_from_dir dir with
      | Ok p ->
        List.iter (fun (cn, (e : Project.dep_entry)) ->
            match e.Project.grant with
            | Some g when List.mem_assoc cn p.Project.deps -> Hashtbl.add nested cn (name, g)
            | _ -> ())
          p.Project.dep_entries;
        List.iter (fun (cn, cd) -> visit ~base:dir ~name:cn ~dep:cd) p.Project.deps
      | Error _ -> ()
    end
  in
  match List.iter (fun (n, d) -> visit ~base:root ~name:n ~dep:d) proj.Project.deps with
  | exception Toolchain_unusable e -> Error e
  | () ->
    Ok { deps =
           Hashtbl.fold (fun _ v acc -> v :: acc) tbl []
           |> List.map (fun d ->
               { d with
                 dc_nested_grants =
                   Hashtbl.find_all nested d.dc_name
                   |> List.map (fun (pkg, g) -> (pkg, g, d.dc_installed))
                   |> List.sort compare })
           |> List.sort (fun a b -> compare a.dc_name b.dc_name);
         unanalyzable =
           Hashtbl.fold (fun n e acc -> (n, e) :: acc) failed []
           |> List.sort compare }

(* ------------------------------------------------------------------ *)
(*  Baseline file                                                      *)
(* ------------------------------------------------------------------ *)

let baseline_path root = Filename.concat root "forge.caps.lock"

(* Which extraction produced the baseline. The two modes compute different
   sets for the same package (see [inferred_caps_of_dir]), so anything that
   diffs against the file on its own initiative -- `forge add`'s gate,
   `forge outdated`'s preview -- must use the mode it was recorded in, or
   every dependency would look widened or narrowed. A file written before
   this line existed has no mode and is read as declared, `forge audit`'s
   default. The line sits above the first [[package]], where
   [read_baseline] ignores it. *)
let baseline_mode path : [ `Declared | `Inferred ] option =
  if not (Sys.file_exists path) then None
  else begin
    let ic = open_in path in
    let rec scan () =
      match input_line ic with
      | exception End_of_file -> None
      | line ->
        let line = String.trim line in
        if line = "[[package]]" then None
        else
          match String.index_opt line '=' with
          | Some i when String.trim (String.sub line 0 i) = "mode" ->
            (match String.trim (String.sub line (i + 1) (String.length line - i - 1)) with
             | "\"inferred\"" -> Some `Inferred
             | "\"declared\"" -> Some `Declared
             | _ -> scan ())
          | _ -> scan ()
    in
    let r = scan () in
    close_in ic;
    r
  end

let baseline_inferred path = baseline_mode path = Some `Inferred

(* A TOML basic string: grant entries hold quotes and commas, which
   [read_baseline_grants] reads back with the TOML reader. *)
let toml_string s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter (function
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\t' -> Buffer.add_string b "\\t"
      | '\r' -> Buffer.add_string b "\\r"
      | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b

let write_baseline ?(inferred = false) path (deps : dep_caps list) =
  let oc = open_out path in
  output_string oc
    "# Capability baseline — written by `forge audit --record`.\n\
     # Each entry is the set of `needs` declarations a dependency ships.\n\
     # `forge audit` fails when a dependency asks for more than is recorded here.\n\n";
  output_string oc
    (Printf.sprintf "mode = %S\n\n" (if inferred then "inferred" else "declared"));
  List.iter
    (fun d ->
      output_string oc "[[package]]\n";
      output_string oc (Printf.sprintf "name = %S\n" d.dc_name);
      output_string oc
        (Printf.sprintf "caps = [%s]\n"
           (String.concat ", " (List.map (fun c -> Printf.sprintf "%S" c) d.dc_caps)));
      (* The project's grant for it, when it has one: a widened or dropped
         grant is new authority too.  No line for no grant, so a grant-free
         baseline reads exactly as before. *)
      (match d.dc_grant with
       | None -> ()
       | Some g ->
         output_string oc
           (Printf.sprintf "grant = [%s]\n" (String.concat ", " (List.map toml_string g))));
      output_string oc "\n")
    deps;
  close_out oc

(** Deliberately a small hand parser over the exact shape [write_baseline]
    emits, matching how [Resolver_lockfile] reads forge.lock. *)
let read_baseline path : (string * string list) list =
  if not (Sys.file_exists path) then []
  else begin
    let ic = open_in path in
    let entries = ref [] and cur_name = ref None in
    let trim = String.trim in
    let unquote s =
      let s = trim s in
      let n = String.length s in
      if n >= 2 && s.[0] = '"' && s.[n - 1] = '"' then String.sub s 1 (n - 2) else s
    in
    (try
       while true do
         let line = trim (input_line ic) in
         if line = "" || String.length line > 0 && line.[0] = '#' then ()
         else if line = "[[package]]" then cur_name := None
         else
           match String.index_opt line '=' with
           | None -> ()
           | Some i ->
             let key = trim (String.sub line 0 i) in
             let value = trim (String.sub line (i + 1) (String.length line - i - 1)) in
             if key = "name" then cur_name := Some (unquote value)
             else if key = "caps" then begin
               let v = trim value in
               let inner =
                 let n = String.length v in
                 if n >= 2 && v.[0] = '[' && v.[n - 1] = ']' then String.sub v 1 (n - 2)
                 else v
               in
               let caps =
                 String.split_on_char ',' inner
                 |> List.map unquote
                 |> List.filter (fun s -> s <> "")
               in
               match !cur_name with
               | Some n -> entries := (n, sorted_uniq caps) :: !entries
               | None -> ()
             end
       done
     with End_of_file -> ());
    close_in ic;
    List.rev !entries
  end

(** The recorded grant of each dependency that has one, from the
    [grant = [...]] lines [write_baseline] emits (read with the TOML reader:
    grant entries hold commas and quotes).  A baseline written before grants
    has none. *)
exception Baseline_error of string

let read_baseline_grants path : (string * string list) list =
  if not (Sys.file_exists path) then []
  else
    match Toml.parse_located (Project.read_file path) with
    | Error (line, msg) ->
      (* Fatal: reading it as "no grants recorded" would forget every
         recorded grant, and a removed grant would no longer escalate. *)
      raise (Baseline_error
               (Printf.sprintf "%s:%d: %s (cannot read the recorded grants; fix or \
                                re-record it with `forge audit --record`)"
                  (Filename.basename path) line msg))
    | Ok doc ->
      List.filter_map (fun pairs ->
          match Toml.get_string pairs "name", List.assoc_opt "grant" pairs with
          | Some n, Some (Toml.Array _) -> Some (n, Toml.get_string_list pairs "grant")
          | _ -> None)
        (Toml.get_all_sections doc "package")

(* ------------------------------------------------------------------ *)
(*  Diffing and reporting                                              *)
(* ------------------------------------------------------------------ *)

type change =
  | Added of string * string list      (** dependency is new; its capabilities *)
  | Widened of string * string list    (** existing dependency, newly-requested caps *)
  | Narrowed of string * string list   (** existing dependency, caps it no longer asks for *)
  | Removed of string                  (** dependency is gone *)
  | Grant_widened of string * string list
  (** the project's grant to a dependency gained these entries *)
  | Grant_narrowed of string * string list
  (** the grant lost these entries *)
  | Grant_removed of string
  (** the dependency had a grant and now has none: no grant means no limit *)
  | Grant_added of string * string list
  (** a dependency recorded without a grant now has this one: a new limit *)

(** Only [Added], [Widened], [Grant_widened] and [Grant_removed] represent new
    authority, and only those fail the audit. A dependency that stops asking
    for a capability, or whose grant narrows or appears, is reported for
    completeness but is not a reason to block a build — narrowing is the
    direction you want.

    Grants are compared entry by entry, as written: an entry not in the
    recorded grant is a widening even when it is in fact narrower than one
    it replaced (`IO.Network` to `IO.NetConnect("a.test")`), which errs on
    the side of review. *)
let is_escalation = function
  | Added (_, caps) -> caps <> []
  | Widened _ | Grant_widened _ | Grant_removed _ -> true
  | Narrowed _ | Removed _ | Grant_narrowed _ | Grant_added _ -> false

(** Whether grant entry [e] adds nothing to the entries [olds]: it is written
    there, or every scope it names is covered by a scope of some entry there.
    Compared as scopes, with the containment test the compiler uses for
    `needs` ([Capture_set.scope_covers]: the capability lattice, then
    [Cap_scope], [Host_scope] or [Name_scope] on the scope argument), so
    [IO.NetConnect("a.test")] is inside [IO.Network], and a reordered option
    list or a path with a trailing [/] is the same grant.  An entry that does
    not parse as `needs` syntax is compared as text: unknown is "new". *)
let grant_entry_covered ~(olds : string list) (e : string) : bool =
  let module C = March_caps.Capture_set in
  let scopes_of text =
    match March_caps.Dep_grants.parse_scope_text text with
    | Error _ -> None
    | Ok entries ->
      Some
        (List.map
           (fun ((path : A.name list), arg) ->
              { C.kind = String.concat "." (List.map (fun (n : A.name) -> n.A.txt) path);
                arg })
           entries)
  in
  List.mem e olds
  ||
  match scopes_of e with
  | None -> false
  | Some need ->
    let have = List.concat (List.filter_map scopes_of olds) in
    List.for_all (fun n -> List.exists (fun h -> C.scope_covers h n) have) need

let diff_grants ~(baseline_grants : (string * string list) list)
    ~(baseline : (string * string list) list) ~(current : dep_caps list) : change list =
  let changes = ref [] in
  List.iter
    (fun d ->
      match List.assoc_opt d.dc_name baseline with
      | None -> changes := Added (d.dc_name, d.dc_caps) :: !changes
      | Some old ->
        let gained = List.filter (fun c -> not (List.mem c old)) d.dc_caps in
        let lost = List.filter (fun c -> not (List.mem c d.dc_caps)) old in
        if gained <> [] then changes := Widened (d.dc_name, gained) :: !changes;
        if lost <> [] then changes := Narrowed (d.dc_name, lost) :: !changes;
        (match List.assoc_opt d.dc_name baseline_grants, d.dc_grant with
         | None, None -> ()
         | Some _, None -> changes := Grant_removed d.dc_name :: !changes
         | None, Some g -> changes := Grant_added (d.dc_name, g) :: !changes
         | Some og, Some g ->
           let gained = List.filter (fun e -> not (grant_entry_covered ~olds:og e)) g in
           let lost = List.filter (fun e -> not (grant_entry_covered ~olds:g e)) og in
           if gained <> [] then changes := Grant_widened (d.dc_name, gained) :: !changes;
           if lost <> [] then changes := Grant_narrowed (d.dc_name, lost) :: !changes))
    current;
  List.iter
    (fun (name, _) ->
      if not (List.exists (fun d -> d.dc_name = name) current) then
        changes := Removed name :: !changes)
    baseline;
  List.rev !changes

(** [diff_grants] against a baseline that records no grants. *)
let diff ~baseline ~current = diff_grants ~baseline_grants:[] ~baseline ~current

let grant_text g = if g = [] then "()" else String.concat ", " g

let string_of_change = function
  | Added (n, []) -> Printf.sprintf "  + %s — new dependency, declares no capabilities" n
  | Added (n, caps) ->
    Printf.sprintf "  + %s — new dependency, declares: %s" n (String.concat ", " caps)
  | Widened (n, caps) ->
    Printf.sprintf "  ! %s — now ALSO needs: %s" n (String.concat ", " caps)
  | Narrowed (n, caps) ->
    Printf.sprintf "  - %s — no longer needs: %s" n (String.concat ", " caps)
  | Removed n -> Printf.sprintf "  - %s — dependency removed" n
  | Grant_widened (n, es) ->
    Printf.sprintf "  ! %s — its grant now ALSO allows: %s" n (String.concat ", " es)
  | Grant_narrowed (n, es) ->
    Printf.sprintf "  - %s — its grant no longer allows: %s" n (String.concat ", " es)
  | Grant_removed n ->
    Printf.sprintf "  ! %s — its grant was REMOVED (no grant: limited only by its own needs)" n
  | Grant_added (n, g) ->
    Printf.sprintf "  - %s — now granted: %s" n (grant_text g)

(* ------------------------------------------------------------------ *)
(*  Entry points                                                       *)
(* ------------------------------------------------------------------ *)

let plural n ~one ~many = if n = 1 then one else many

let change_dep = function
  | Added (n, _) | Widened (n, _) | Narrowed (n, _) | Removed n
  | Grant_widened (n, _) | Grant_narrowed (n, _) | Grant_removed n | Grant_added (n, _) -> n

(** The closing line over [escalations]: counted by dependency (one can
    both ask for more and have its grant widened), and worded by what
    changed: capabilities a dependency asks for, or a grant the project
    widened or dropped. *)
let escalation_summary (escalations : change list) : string =
  let deps_of p = List.sort_uniq compare (List.map change_dep (List.filter p escalations)) in
  let asking = deps_of (function Added _ | Widened _ -> true | _ -> false) in
  let granting = deps_of (function Grant_widened _ | Grant_removed _ -> true | _ -> false) in
  let all = List.sort_uniq compare (asking @ granting) in
  let n = List.length all in
  let deps = Printf.sprintf "%d dependenc%s" n (plural n ~one:"y" ~many:"ies") in
  match asking, granting with
  | _, [] -> Printf.sprintf "%s %s asking for capabilities %s did not have." deps
               (plural n ~one:"is" ~many:"are") (plural n ~one:"it" ~many:"they")
  | [], _ -> Printf.sprintf "%s %s a grant that was widened or removed." deps
               (plural n ~one:"has" ~many:"have")
  | _ -> Printf.sprintf "%s %s new authority to review (capabilities asked for, or a \
                         grant widened or removed)." deps (plural n ~one:"has" ~many:"have")

(* How many lines of a reason to print per dependency. `march caps` on a
   dependency with real type errors prints every one of them; the first few
   say what is wrong, and `march check` reproduces the rest. *)
let reason_lines = 8

(** List every dependency whose capability set could not be computed, and
    why. Printed by every mode that collected any, flag or not: with
    [--allow-unanalyzable] these are excluded from the gate, never from the
    report. *)
let print_unanalyzable ~allowed (un : (string * string) list) =
  if un <> [] then begin
    let n = List.length un in
    Printf.printf "%d dependenc%s NOT ANALYZABLE — capability set unknown%s:\n" n
      (plural n ~one:"y" ~many:"ies")
      (if allowed then " (excluded from the gate by --allow-unanalyzable)" else "");
    List.iter
      (fun (name, reason) ->
        Printf.printf "  ? %s — NOT ANALYZABLE\n" name;
        let lines =
          String.split_on_char '\n' (String.trim reason)
          |> List.filter (fun l -> String.trim l <> "")
        in
        List.iteri
          (fun i l -> if i < reason_lines then Printf.printf "      %s\n" l)
          lines;
        let more = List.length lines - reason_lines in
        if more > 0 then Printf.printf "      … %d more line%s\n" more (plural more ~one:"" ~many:"s"))
      un;
    print_endline ""
  end

let unanalyzable_hint =
  "Fix them (`march check` over the dependency reproduces the error), or pass \
   --allow-unanalyzable to gate on the analyzable subset while these stay listed."

(** One dependency's report line: its capabilities, then its grant from
    the project's forge.toml ("no grant" when it has none, so an ungranted
    dependency is visible in review), then any grant another package's
    forge.toml writes for it, marked applied (written as a nested grant),
    or not applied when the dependency is not installed. *)
let describe_dep (d : dep_caps) : string =
  let caps =
    if not d.dc_installed then "not installed (run `forge deps`)"
    else if d.dc_caps = [] then "no capabilities"
    else String.concat ", " d.dc_caps
  in
  let grant = match d.dc_grant with
    | None -> "no grant"
    | Some g -> "grant: " ^ grant_text g
  in
  let nested =
    List.map (fun (pkg, g, applied) ->
        Printf.sprintf "; grant from %s's forge.toml %s (%s)" pkg
          (if applied then "applied" else "not applied: not installed") (grant_text g))
      d.dc_nested_grants
  in
  Printf.sprintf "  %s — %s — %s%s" d.dc_name caps grant (String.concat "" nested)

let print_sets ~inferred (c : collected) =
  if c.deps = [] && c.unanalyzable = [] then print_endline "no dependencies"
  else
    List.iter (fun d -> print_endline (describe_dep d)) c.deps;
  print_endline "";
  print_endline (scope_note ~inferred)

(** Print the capability set of every dependency. *)
let show ?(inferred = false) (proj : Project.project) : (unit, string) result =
  match collect ~inferred proj with
  | Error e -> Error e
  | Ok c ->
    print_sets ~inferred c;
    print_endline "";
    print_unanalyzable ~allowed:false c.unanalyzable;
    Ok ()

let record ?(inferred = false) ?(allow_unanalyzable = false) (proj : Project.project)
  : (unit, string) result =
  match collect ~inferred proj with
  | Error e -> Error e
  | Ok c ->
  let deps = c.deps in
  let missing = List.filter (fun d -> not d.dc_installed) deps in
  if missing <> [] then
    Error
      (Printf.sprintf
         "cannot record a baseline while %d dependenc%s not installed (%s) — run \
          `forge deps` first.\n\
          Recording now would treat them as asking for nothing, and a later \
          install would look like an escalation."
         (List.length missing)
         (if List.length missing = 1 then "y is" else "ies are")
         (String.concat ", " (List.map (fun d -> d.dc_name) missing)))
  else if c.unanalyzable <> [] && not allow_unanalyzable then begin
    print_unanalyzable ~allowed:false c.unanalyzable;
    let n = List.length c.unanalyzable in
    Error
      (Printf.sprintf
         "refusing to record a baseline while %d dependenc%s cannot be analyzed: \
          recording %s would treat %s as asking for nothing.\n%s"
         n (if n = 1 then "y" else "ies")
         (plural n ~one:"it" ~many:"them")
         (plural n ~one:"it" ~many:"them")
         unanalyzable_hint)
  end
  else begin
    let path = baseline_path proj.Project.root in
    (* An unanalyzable dependency's previously recorded set is carried over
       unchanged: dropping it would erase a reviewed baseline, and writing an
       empty one would record "asks for nothing". One that was never
       recorded stays out of the file until it can be analyzed. *)
    let previous = read_baseline path in
    let carried =
      List.filter_map
        (fun (name, _) ->
          match List.assoc_opt name previous with
          | Some caps ->
            Some { dc_name = name; dc_caps = caps; dc_installed = true;
                   dc_grant = Option.map fst (Project.grant_of proj name);
                   dc_nested_grants = [] }
          | None -> None)
        c.unanalyzable
    in
    write_baseline ~inferred path
      (List.sort (fun a b -> compare a.dc_name b.dc_name) (deps @ carried));
    print_unanalyzable ~allowed:true c.unanalyzable;
    Printf.printf "recorded %d dependenc%s to %s\n" (List.length deps)
      (if List.length deps = 1 then "y" else "ies")
      (Filename.basename path);
    if c.unanalyzable <> [] then
      Printf.printf
        "not recorded: %d unanalyzable dependenc%s (%d previously recorded set%s \
         kept as-is)\n"
        (List.length c.unanalyzable)
        (plural (List.length c.unanalyzable) ~one:"y" ~many:"ies")
        (List.length carried)
        (plural (List.length carried) ~one:"" ~many:"s");
    Ok ()
  end

(** Compare against the recorded baseline. Returns the exit code: 0 when the
    audit passes, 1 when a dependency gained authority — or, without
    [allow_unanalyzable], when any dependency could not be analyzed. *)
let check_proj ?(inferred = false) ?(allow_unanalyzable = false) (proj : Project.project)
  : (int, string) result =
  match collect ~inferred proj with
  | Error e -> Error e
  | Ok c ->
  let path = baseline_path proj.Project.root in
  let current = c.deps in
  let un_names = List.map fst c.unanalyzable in
  (* Without the flag an unanalyzable dependency fails the audit: its set is
     unknown, so the audit cannot vouch for it. *)
  let unanalyzable_verdict () =
    print_unanalyzable ~allowed:allow_unanalyzable c.unanalyzable;
    if c.unanalyzable <> [] && not allow_unanalyzable then begin
      let n = List.length c.unanalyzable in
      Printf.printf "%d dependenc%s could not be analyzed, so this audit cannot vouch for %s.\n"
        n (if n = 1 then "y" else "ies") (plural n ~one:"it" ~many:"them");
      print_endline unanalyzable_hint;
      1
    end
    else 0
  in
  if not (Sys.file_exists path) then begin
    print_endline "no capability baseline recorded.";
    print_endline "";
    print_sets ~inferred c;
    print_endline "";
    print_endline "Record the current set with `forge audit --record`, commit \
                   forge.caps.lock, and this command will fail whenever a \
                   dependency asks for more.";
    print_endline "";
    Ok (unanalyzable_verdict ())
  end
  else begin
    (match baseline_mode path with
     | Some m when (m = `Inferred) <> inferred ->
       Printf.printf
         "warning: %s was recorded %s; comparing it %s reports differences \
          that are only the extraction mode. Run `forge audit%s`.\n\n"
         (Filename.basename path)
         (if m = `Inferred then "with --inferred" else "from `needs` declarations")
         (if inferred then "with --inferred" else "without --inferred")
         (if m = `Inferred then " --inferred" else "")
     | _ -> ());
    (* Gate on the analyzable subset: an unanalyzable dependency's baseline
       entry is set aside rather than compared, so it is neither reported as
       removed nor as unchanged. It is listed below instead. *)
    let baseline =
      List.filter (fun (n, _) -> not (List.mem n un_names)) (read_baseline path)
    in
    match read_baseline_grants path with
    | exception Baseline_error m -> Error m
    | baseline_grants ->
    let changes = diff_grants ~baseline_grants ~baseline ~current in
    let escalations = List.filter is_escalation changes in
    let escalation_code =
      if changes = [] then begin
        Printf.printf "capabilities unchanged across %d %sdependenc%s\n"
          (List.length current)
          (if c.unanalyzable = [] then "" else "analyzable ")
          (if List.length current = 1 then "y" else "ies");
        0
      end
      else begin
        List.iter (fun c -> print_endline (string_of_change c)) changes;
        print_endline "";
        if escalations = [] then begin
          print_endline "No new capabilities requested. Refresh the baseline with \
                         `forge audit --record`.";
          0
        end
        else begin
          print_endline (escalation_summary escalations);
          print_endline "Review the change, then accept it with `forge audit --record`.";
          1
        end
      end
    in
    if c.unanalyzable <> [] then print_endline "";
    let un_code = unanalyzable_verdict () in
    Ok (max escalation_code un_code)
  end

(** CLI entry. [record] rewrites the baseline; otherwise compare against it.
    Returns the process exit code so the caller can gate CI on it. *)
let run ?(record_mode = false) ?(inferred = false) ?(allow_unanalyzable = false) ()
  : (int, string) result =
  if allow_unanalyzable && not inferred then
    Error "--allow-unanalyzable only applies with --inferred: reading `needs` \
           declarations never fails to analyze a dependency."
  else
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    if record_mode then
      match record ~inferred ~allow_unanalyzable proj with
      | Ok () -> Ok 0
      | Error m -> Error m
    else check_proj ~inferred ~allow_unanalyzable proj

(* ------------------------------------------------------------------ *)
(*  `forge audit --why CAPABILITY`                                     *)
(* ------------------------------------------------------------------ *)

(* Which dependencies hold a capability, and by which dependency paths the
   project reaches them.  The answer is a Datalog query, and the only Datalog
   engine is the March one (stdlib/datalog.march), so the forge-march program
   answers it (forge/march/cmd_audit.march).  This side does what a March
   program cannot do yet: it reads each dependency's capability set, which
   takes the compiler's parser, and takes the capability lattice from the
   compiler's own table.  It hands both over in a facts file. *)

(** A capability's kind: its name without the scope. ["IO.FileRead(/etc)"]
    is of kind ["IO.FileRead"]. *)
let kind_of (cap : string) : string =
  match String.index_opt cap '(' with
  | Some i -> String.sub cap 0 i
  | None -> cap

(** One field of the facts file: tab, newline and backslash escaped. *)
let facts_field (s : string) : string =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '\t' -> Buffer.add_string b "\\t"
      | '\n' -> Buffer.add_string b "\\n"
      | '\\' -> Buffer.add_string b "\\\\"
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

(** The facts file for one question (the format is described at the top of
    forge/march/cmd_audit.march).  Only installed dependencies are listed:
    one that is not installed has an unknown set, which the caller reports. *)
let why_facts ~(asked : string) (deps : dep_caps list) : string =
  let line fields = String.concat "\t" (List.map facts_field fields) ^ "\n" in
  let known = List.filter (fun d -> d.dc_installed) deps in
  String.concat ""
    ([ line [ "asked"; asked ] ]
     @ List.filter_map
         (fun (k, parent) -> Option.map (fun p -> line [ "parent"; k; p ]) parent)
         March_caps.Cap_lattice.hierarchy
     @ List.map (fun d -> line [ "pkg"; d.dc_name ]) known
     @ List.concat_map
         (fun d -> List.map (fun c -> line [ "needs"; d.dc_name; c; kind_of c ]) d.dc_caps)
         known
     @ List.filter_map
         (fun d -> Option.map (fun g -> line [ "grant"; d.dc_name; grant_text g ]) d.dc_grant)
         known)

(** The capability a [--why] argument names, or why it names none. *)
let why_capability ?(flag = "--why") (text : string) : (string, string) result =
  let cap = String.trim text in
  if cap = "" then Error (flag ^ " needs a capability, such as IO.Network")
  else if String.contains cap '(' then
    Error
      (Printf.sprintf
         "%s takes a capability without a scope: write `%s`. Each answer is listed with the \
          capability as it is declared."
         flag (kind_of cap))
  else
    match March_caps.Cap_lattice.suggest_cap cap with
    | Some known -> Error (Printf.sprintf "`%s` is not a capability. Did you mean `%s`?" cap known)
    | None -> Ok cap

(** `forge audit --why CAP`.  Returns the exit code. *)
let why ?(inferred = false) ?(explain = false) ~(cap : string) () : (int, string) result =
  match why_capability cap with
  | Error e -> Error e
  | Ok asked ->
    match Project.load () with
    | Error e -> Error e
    | Ok proj ->
      match collect ~inferred proj with
      | Error e -> Error e
      | Ok c ->
        let file = Filename.temp_file "forge-audit-why" ".facts" in
        Fun.protect ~finally:(fun () -> try Sys.remove file with Sys_error _ -> ())
          (fun () ->
             Out_channel.with_open_bin file (fun oc -> output_string oc (why_facts ~asked c.deps));
             match March_program.run ([ "audit-why" ] @ (if explain then [ "--explain" ] else []) @ [ file ]) with
             | None ->
               Error
                 "`forge audit --why` runs in the forge-march program, which was not found next to forge (or \
                  FORGE_MARCH_BIN is `off`). Set FORGE_MARCH_BIN to its path."
             | Some status when status <> 0 -> Ok status
             | Some _ ->
               (* A dependency whose set is unknown may hold the capability
                  too: say so, never count it as holding nothing. *)
               let missing = List.filter (fun d -> not d.dc_installed) c.deps in
               print_endline "";
               if missing <> [] then begin
                 let n = List.length missing in
                 Printf.printf "%d dependenc%s not installed, capability set unknown (run `forge deps`): %s\n\n" n
                   (plural n ~one:"y is" ~many:"ies are")
                   (String.concat ", " (List.map (fun d -> d.dc_name) missing))
               end;
               print_unanalyzable ~allowed:false c.unanalyzable;
               print_endline (scope_note ~inferred);
               Ok 0)

(* ------------------------------------------------------------------ *)
(*  Gating a dependency change (`forge add`)                           *)
(* ------------------------------------------------------------------ *)

(** Lockfile entries that [after] adds or changes relative to [before]: a new
    name, or the same name at a different source, version, commit or tree
    hash. That is exactly the set of dependencies whose code a `forge add`
    brought in or swapped, and the only ones its gate analyzes. *)
let touched_entries ~(before : Resolver_lockfile.entry list)
    ~(after : Resolver_lockfile.entry list) : string list =
  let module LF = Resolver_lockfile in
  List.filter_map
    (fun (e : LF.entry) ->
       match List.find_opt (fun (o : LF.entry) -> o.LF.name = e.LF.name) before with
       | Some o
         when o.LF.source = e.LF.source && o.LF.version = e.LF.version
              && o.LF.commit = e.LF.commit && o.LF.hash = e.LF.hash ->
         None
       | _ -> Some e.LF.name)
    after
  |> sorted_uniq

(** Merge [updates] into the baseline at [path], keeping every other entry and
    the recorded mode. *)
let update_baseline ~inferred path (updates : dep_caps list) =
  let grants = read_baseline_grants path in
  let kept =
    read_baseline path
    |> List.filter (fun (n, _) -> not (List.exists (fun d -> d.dc_name = n) updates))
    |> List.map (fun (n, caps) ->
        { dc_name = n; dc_caps = caps; dc_installed = true;
          dc_grant = List.assoc_opt n grants; dc_nested_grants = [] })
  in
  write_baseline ~inferred path
    (List.sort (fun a b -> compare a.dc_name b.dc_name) (kept @ updates))

(** The capability check `forge add` runs once the new dependency is resolved,
    before it is kept: the xz/event-stream moment, when a dependency arrives
    or changes.

    [touched] is what the add changed ([touched_entries]). With no
    forge.caps.lock the project has not adopted the audit, so this only
    reports what the new code declares and never blocks. With one, each
    touched dependency is analyzed in the mode the baseline was recorded in
    and compared against its entry. Asking for a capability it did not have
    (or, for a new dependency, asking for any), or being unanalyzable in
    inferred mode, is refused unless [accept] -- `--accept-caps` -- in which
    case the accepted sets are merged into forge.caps.lock, as a
    `forge audit --record` would, but without touching any other entry.
    [Error] means the caller must undo the add. *)
let gate_dependency_change ?(for_deps = false) ~(accept : bool)
    ~(touched : string list) (proj : Project.project) : (unit, string) result =
  if touched = [] then Ok ()
  else begin
    let path = baseline_path proj.Project.root in
    if not (Sys.file_exists path) && for_deps then
      (* `forge deps` in a project that never recorded a baseline: it has not
         adopted the audit, and a plain install should not start printing
         capability reports. *)
      Ok ()
    else if not (Sys.file_exists path) then begin
      (* Declared mode: a parse, no `march caps` run, so an add in a project
         that never recorded a baseline costs nothing extra. *)
      match collect ~only:touched proj with
      | Error _ -> Ok ()
      | Ok c ->
        List.iter
          (fun d ->
             if d.dc_installed then
               Printf.printf "capabilities: %s — %s\n" d.dc_name
                 (if d.dc_caps = [] then "none declared" else String.concat ", " d.dc_caps))
          c.deps;
        print_endline
          "(no forge.caps.lock: record one with `forge audit --record` to have \
           `forge add` refuse a dependency that asks for new capabilities)";
        Ok ()
    end
    else begin
      let inferred = baseline_inferred path in
      match collect ~inferred ~only:touched proj with
      | Error e -> Error e
      | Ok c ->
        let baseline =
          List.filter (fun (n, _) -> List.mem n touched) (read_baseline path)
        in
        match read_baseline_grants path with
        | exception Baseline_error m -> Error m
        | all_grants ->
        let baseline_grants = List.filter (fun (n, _) -> List.mem n touched) all_grants in
        let changes =
          diff_grants ~baseline_grants ~baseline ~current:c.deps
          |> List.filter (function Removed _ -> false | _ -> true)
        in
        let escalations = List.filter is_escalation changes in
        if escalations = [] && c.unanalyzable = [] then begin
          Printf.printf "capabilities: no new authority requested (%s)\n"
            (String.concat ", " touched);
          Ok ()
        end
        else begin
          print_endline "capability changes against forge.caps.lock:";
          List.iter (fun ch -> print_endline (string_of_change ch)) changes;
          print_unanalyzable ~allowed:accept c.unanalyzable;
          if accept then begin
            update_baseline ~inferred path c.deps;
            Printf.printf "accepted with --accept-caps; %s updated for %s\n"
              (Filename.basename path)
              (String.concat ", " (List.map (fun d -> d.dc_name) c.deps));
            Ok ()
          end
          else
            Error
              (Printf.sprintf
                 (if for_deps then
                    "%s asks for capabilities forge.caps.lock does not grant it; \
                     forge.lock was left as it was (your forge.toml edit is \
                     kept).\n\
                     Review the change above, then re-run `forge deps \
                     --accept-caps` to lock it and record the new set."
                  else
                    "%s asks for capabilities forge.caps.lock does not grant it; \
                     forge.toml and forge.lock were left as they were.\n\
                     Review the change above, then re-run with --accept-caps to \
                     add it and record the new set.")
                 (String.concat ", "
                    (List.map
                       (function
                         | Added (n, _) | Widened (n, _) | Grant_widened (n, _)
                         | Grant_added (n, _) | Grant_narrowed (n, _) -> n
                         | Narrowed (n, _) | Removed n | Grant_removed n -> n)
                       escalations
                     @ List.map fst c.unanalyzable)))
        end
    end
  end

(** `forge deps` under the same gate as `forge add`
    (specs/todos/2026-08-04-dependency-cap-audit-followups.md, "forge deps
    after a hand-edited version bump is not gated").

    [resolve] is the install itself ([Cmd_deps.run]); it rewrites forge.lock.
    The gate then checks exactly the entries that rewrite added or changed
    ([touched_entries]), so the questions the todo left open answer
    themselves:
    - The offline/restore path (a fresh clone, CI, `--offline`) installs what
      forge.lock already says. Nothing is touched, so nothing is analyzed and
      nothing can be refused: restoring a locked tree never needs a flag.
    - A hand-edited bump re-resolves, the bumped entry moves, and a widening
      is refused exactly as `forge add` refuses one: the delta is printed and
      forge.lock is written back byte-for-byte (removed if there was none).
      forge.toml is the user's own edit and is kept; the next `forge deps`
      will re-resolve and refuse again until the change is accepted.
    - `--accept-caps` acknowledges it, the same flag `forge add` takes.
    Without a forge.caps.lock this is a plain install (see [for_deps]).
    The newly fetched code stays in the dependency cache, as after a refused
    `forge add`; a registry or git dependency is built from the coordinate
    forge.lock names, so the restored lock keeps the old version in use. *)
let deps_with_gate ~(accept : bool) ~(resolve : unit -> (unit, string) result)
    : (unit, string) result =
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    let lock_path = Filename.concat proj.Project.root "forge.lock" in
    let old_lock =
      if Sys.file_exists lock_path then Some (Project.read_file lock_path) else None in
    let entries () =
      match Resolver_lockfile.read lock_path with
      | Ok (es, _) -> es
      | Error _ -> []
    in
    let before = entries () in
    match resolve () with
    | Error e -> Error e
    | Ok () ->
      let touched = touched_entries ~before ~after:(entries ()) in
      (match
         Result.bind (Project.load ())
           (gate_dependency_change ~for_deps:true ~accept ~touched)
       with
       | Ok () -> Ok ()
       | Error msg ->
         (match old_lock with
          | Some l ->
            let oc = open_out_bin lock_path in
            output_string oc l;
            close_out oc
          | None -> (try Sys.remove lock_path with Sys_error _ -> ()));
         Error msg)

(* ------------------------------------------------------------------ *)
(*  Previewing an upgrade (`forge outdated`)                           *)
(* ------------------------------------------------------------------ *)

(** The capability set of a package tree that is not installed as a
    dependency (a newer release extracted to a scratch directory), in the
    given mode. Inferred mode analyzes it under its own forge.toml's lib
    path; if its dependencies are not installed that is an [Error], never an
    empty set. *)
let caps_of_tree ~inferred dir : (string list, string) result =
  if not inferred then Ok (caps_of_dir dir)
  else
    let env_prefix =
      match Project.load_from_dir dir with
      | Ok dp -> Cmd_build.lib_path_env ~grants:false dp
      | Error _ -> ""
    in
    inferred_caps_of_dir ~env_prefix dir

(** One line describing what upgrading from [before] to [after] would ask
    for, or [None] when it asks for nothing new. *)
let upgrade_caps_note ~(before : string list) ~(after : string list) : string option =
  match List.filter (fun c -> not (List.mem c before)) after with
  | [] -> None
  | gained -> Some ("asks for NEW capabilities: " ^ String.concat ", " gained)

(** The capability set [name] has now: its forge.caps.lock entry when one is
    recorded (the reviewed set, which is what an upgrade must be compared
    against), else what the installed copy computes to in [inferred] mode. *)
let current_caps ~inferred (proj : Project.project) name : string list option =
  let path = baseline_path proj.Project.root in
  match List.assoc_opt name (read_baseline path) with
  | Some caps -> Some caps
  | None ->
    (match collect ~inferred ~only:[ name ] proj with
     | Ok { deps = [ d ]; _ } when d.dc_installed -> Some d.dc_caps
     | _ -> None)

(* ------------------------------------------------------------------ *)
(*  --laws: law coverage (specs/2026-11-04-law-coverage-design.md §4)  *)
(* ------------------------------------------------------------------ *)

(** [--strength] refines the law report; alone it means nothing. *)
let laws_flags ~laws ~strength : (unit, string) result =
  if strength && not laws then Error "--strength only applies with --laws" else Ok ()

(* The module a source file declares: its first top-level `mod Name do`. *)
let module_of_file (f : string) : string option =
  match In_channel.with_open_bin f In_channel.input_all with
  | exception Sys_error _ -> None
  | text ->
    List.find_map
      (fun l ->
        match String.split_on_char ' ' l with
        | "mod" :: name :: "do" :: _ when name <> "" -> Some name
        | _ -> None)
      (String.split_on_char '\n' text)

(** The law coverage report of [files], one block per module.  A file's own
    check sees only the laws of the modules it uses, so the package is
    checked through ONE generated entry that uses every module of [files]
    (all on [lib_path_env]) with `march --check --law-coverage-all
    [--law-strength]`: every law of the package is loaded, and every module's
    block counts them all.  A to-do list, not a gate: [Error] only when the
    check itself fails. *)
let law_report ?(display = Fun.id) ~lib_path_env ~strength (files : string list) : (string list, string) result =
  let mods = List.sort_uniq compare (List.filter_map module_of_file files) in
  let dir = Filename.temp_dir "forge_laws" "" in
  let entry = Filename.concat dir "forge_law_audit.march" in
  Out_channel.with_open_bin entry (fun oc ->
      output_string oc "mod ForgeLawAudit do\n";
      List.iter (fun m -> Printf.fprintf oc "  use %s\n" m) mods;
      output_string oc "end\n");
  let out = Filename.concat dir "out" in
  let code =
    Sys.command
      (Printf.sprintf "%smarch --check --law-coverage-all%s %s >%s 2>&1" lib_path_env
         (if strength then " --law-strength" else "") (Filename.quote entry) (Filename.quote out))
  in
  let text = try In_channel.with_open_bin out In_channel.input_all with Sys_error _ -> "" in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  let lines = String.split_on_char '\n' text in
  if code <> 0 then begin
    List.iter prerr_endline lines;
    Error
      (Printf.sprintf "law coverage: the check failed in %s" (String.concat ", " (List.map display files)))
  end
  else
    (* The report's own lines, not the check's diagnostics (whose source
       excerpts and carets are indented too). *)
    let report_prefixes =
      [ "law coverage: "; "  uncovered ("; "  unproved only  "; "  covered  "; "  impl "; "  higher-order ";
        "    strength: "; "    survives: " ]
    in
    Ok (List.filter (fun l -> List.exists (fun prefix -> String.starts_with ~prefix l) report_prefixes) lines)

(** [forge audit --laws]: the report over the modules of the package's own
    `lib/` and `src/` files, with both directories on the lib path.  Needs no
    [forge.caps.lock]; exits 0 unless a check fails. *)
let run_laws ~strength () : (int, string) result =
  match Project.load () with
  | Error e -> Error e
  | Ok proj -> (
    (* [env_pfx]: the toolchain's PATH entry and the project's grants
       (MARCH_DEP_GRANTS), as forge test runs under them. *)
    let _, _, lib_paths, env_pfx = Cmd_test.project_env proj in
    let src = Filename.concat proj.Project.root "src" in
    let paths = lib_paths @ (if Sys.file_exists src then [ src ] else []) in
    let lib_path_env = Printf.sprintf "%sMARCH_LIB_PATH=%s " env_pfx (Cmd_test.quoted_paths paths) in
    let root = proj.Project.root ^ Filename.dir_sep in
    let display f =
      if String.starts_with ~prefix:root f then String.sub f (String.length root) (String.length f - String.length root) else f
    in
    match law_report ~display ~lib_path_env ~strength (Cmd_test.project_sources proj.Project.root) with
    | Ok lines -> List.iter print_endline lines; Ok 0
    | Error e -> Error e)
