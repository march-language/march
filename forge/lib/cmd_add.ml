(** forge add — add a dependency to forge.toml

    Usage:
      forge add <name> --git <url> [--tag v1.0 | --branch main | --rev abc123]
      forge add <name> --path ../local-lib
      forge add <name>                          (registry dep: `~>` its newest release)

    Textually appends to the [deps] (or [dev-deps]) section, preserving
    existing comments and formatting.  Then runs `forge deps` to resolve (when
    that fails, forge.toml and forge.lock are put back and the add fails), and
    checks what the change asks for against forge.caps.lock
    ([Cmd_audit.gate_dependency_change]): a dependency that arrives or changes
    asking for capabilities the baseline does not grant is refused, and
    forge.toml and forge.lock are put back byte-for-byte, unless
    [accept_caps] (`--accept-caps`). *)

(* ------------------------------------------------------------------ *)
(*  Serialize a dep to an inline TOML table                           *)
(* ------------------------------------------------------------------ *)

(** [dep]'s keys, each as [key = "value"]. *)
let dep_keys (dep : Project.dep) =
  let key k v = Printf.sprintf "%s = \"%s\"" k v in
  match dep with
  | RegistryDep { version } -> [ key "registry" "forge"; key "version" version ]
  | GitTagDep { url; tag } -> [ key "git" url; key "tag" tag ]
  | GitBranchDep { url; branch } -> [ key "git" url; key "branch" branch ]
  | GitRevDep { url; rev } -> [ key "git" url; key "rev" rev ]
  | PathDep path -> [ key "path" path ]

let dep_to_inline_toml dep = "{ " ^ String.concat ", " (dep_keys dep) ^ " }"

(* ------------------------------------------------------------------ *)
(*  Find or create a [deps] / [dev-deps] section and append the entry *)
(* ------------------------------------------------------------------ *)

(** Insert a dep line into the raw toml text.  Finds the target section
    header and appends the line after the last non-blank line in that
    section (before the next section header or EOF). *)
let insert_dep_line text ~section ~name ~dep =
  let line = Printf.sprintf "%s = %s" name (dep_to_inline_toml dep) in
  let lines = String.split_on_char '\n' text in
  let section_header = Printf.sprintf "[%s]" section in
  (* Find the section, insert after its last key *)
  let rec scan acc in_section = function
    | [] ->
      if in_section then
        (* Section was the last thing in the file — just append *)
        List.rev (line :: acc)
      else
        (* Section not found — append it at end *)
        List.rev acc @ [""; section_header; line]
    | hd :: tl ->
      let trimmed = String.trim hd in
      if in_section then begin
        (* Check if we hit the next section header *)
        if String.length trimmed >= 1 && trimmed.[0] = '[' then
          (* Insert before this header *)
          List.rev (hd :: "" :: line :: acc) @ tl
        else
          scan (hd :: acc) true tl
      end else begin
        if trimmed = section_header then
          scan (hd :: acc) true tl
        else
          scan (hd :: acc) false tl
      end
  in
  String.concat "\n" (scan [] false lines)

(* ------------------------------------------------------------------ *)
(*  Replace the entry a dependency already has (--force)               *)
(* ------------------------------------------------------------------ *)

(** Write [dep] over [name]'s entry in [section], inline or a
    [[section.name]] table; [None] when it has none.  The entry's grant is
    kept: it limits what the dependency may do, and losing it would lift the
    limit without a word.  A further entry for the same name is taken out,
    since only the first counts. *)
let replace_dep text ~section ~name ~dep =
  let doc = Toml.parse text in
  let lines = Array.of_list (String.split_on_char '\n' text) in
  (* The lines (from 0) of the key that starts on [line] (from 1): an array
     in its value may go on for several, as [Toml.parse_located] reads it. *)
  let span line =
    let body i = Toml.strip_comment lines.(i) in
    let first = line - 1 in
    let after_eq =
      let l = body first in
      match String.index_opt l '=' with
      | Some i -> String.sub l (i + 1) (String.length l - i - 1)
      | None -> "" in
    let rec go last value =
      if Toml.opens_unclosed value && last + 1 < Array.length lines
      then go (last + 1) (value ^ " " ^ body (last + 1))
      else last in
    (first, go first after_eq) in
  let inline =
    Toml.get_all_sections_at doc section
    |> List.concat_map (fun ls ->
        List.filter_map (fun (k, v, l) -> if k = name then Some (`Inline (v, l)) else None)
          ls.Toml.sec_pairs) in
  let tables =
    List.map (fun ls -> `Table ls) (Toml.get_all_sections_at doc (section ^ "." ^ name)) in
  match inline @ tables with
  | [] -> None
  | first :: others ->
    let gone = Array.make (Array.length lines) false in
    let drop (a, b) = for i = a to b do gone.(i) <- true done in
    (* Line number -> the lines that take its place. *)
    let put = Hashtbl.create 1 in
    (match first with
     | `Inline (v, l) ->
       let a, b = span l in
       drop (a, b);
       let grant =
         match v with
         | Toml.InlineTable t when List.mem_assoc "grant" t ->
           [ Printf.sprintf "grant = [%s]"
               (String.concat ", " (List.map Cmd_audit.toml_string (Toml.get_string_list t "grant"))) ]
         | _ -> [] in
       let key = String.sub lines.(a) 0 (String.index lines.(a) '=') in
       let comment =
         match Toml.comment_start lines.(b) with
         | Some i -> "  " ^ String.sub lines.(b) i (String.length lines.(b) - i)
         | None -> "" in
       Hashtbl.replace put a
         [ Printf.sprintf "%s= { %s }%s" key (String.concat ", " (dep_keys dep @ grant)) comment ]
     | `Table ls ->
       List.iter (fun (k, _, l) -> if List.mem k Project.dep_table_keys then drop (span l))
         ls.Toml.sec_pairs;
       let header = ls.Toml.sec_line - 1 in
       Hashtbl.replace put header (lines.(header) :: dep_keys dep));
    List.iter (function
        | `Inline (_, l) -> drop (span l)
        | `Table ls ->
          let last = List.fold_left (fun m (_, _, l) -> max m (snd (span l)))
              (ls.Toml.sec_line - 1) ls.Toml.sec_pairs in
          drop (ls.Toml.sec_line - 1, last))
      others;
    Array.to_list lines
    |> List.mapi (fun i l ->
        match Hashtbl.find_opt put i with
        | Some ls -> ls
        | None -> if gone.(i) then [] else [ l ])
    |> List.concat |> String.concat "\n" |> Option.some

(* ------------------------------------------------------------------ *)
(*  The requirement for a registry package                             *)
(* ------------------------------------------------------------------ *)

let ask_registry name =
  let ( let* ) = Result.bind in
  let registry = Registry_query.registry_base_url () in
  Result.map_error (fun e -> Printf.sprintf "cannot add `%s`: %s" name e)
    (let* binary = Registry_query.compile_client ~quiet:true () in
     let* versions = Registry_query.available_versions ~binary ~registry name in
     match Registry_query.pick_latest versions with
     | None -> Error (Printf.sprintf "%s has no release of it that can be installed" registry)
     | Some latest -> Registry_query.requirement_for latest)

(* ------------------------------------------------------------------ *)
(*  Main command                                                       *)
(* ------------------------------------------------------------------ *)

let run ?(accept_caps = false) ~name ~git ~tag ~branch ~rev ~path ~dev ~dev_only ~test_dep ~force () =
  match Project.load () with
  | Error msg -> Error msg
  | Ok proj ->
    (* Validate: at most one scope flag *)
    let scope_flags = List.length (List.filter Fun.id [dev; dev_only; test_dep]) in
    if scope_flags > 1 then
      Error "only one of --dev, --dev-only, --test may be specified"
    else
    (* Build the dep value from flags *)
    let dep_result = match git, path with
      | Some url, _ ->
        (match tag, branch, rev with
         | Some t, _, _ -> Ok (Project.GitTagDep { url; tag = t })
         | _, Some b, _ -> Ok (Project.GitBranchDep { url; branch = b })
         | _, _, Some r -> Ok (Project.GitRevDep { url; rev = r })
         | None, None, None ->
           Ok (Project.GitBranchDep { url; branch = "main" }))
      | None, Some p -> Ok (Project.PathDep p)
      | None, None ->
        (* The version is filled in below, once the add is known to go ahead. *)
        Ok (Project.RegistryDep { version = "" })
    in
    (* Offline, a registry or remote dependency cannot be added: resolving
       it is a fetch (and for the registry, version solving). Refuse before
       forge.toml is touched, so a refused add leaves no half-added entry. A
       path dependency needs nothing remote and is still accepted. *)
    let dep_result = match dep_result with
      | Ok (Project.PathDep _) | Error _ -> dep_result
      | Ok dep ->
        let what = match dep with
          | Project.RegistryDep _ ->
            Printf.sprintf "add registry dependency `%s` (it must be resolved against the registry)" name
          | _ -> Printf.sprintf "add dependency `%s` (it must be fetched)" name
        in
        Result.map (fun () -> dep)
          (Net_gate.permit ~what
             ~remedy:"Run `forge add` with network access, or add a path \
                      dependency (--path) instead.")
    in
    match dep_result with
    | Error msg -> Error msg
    | Ok dep ->
      let section, existing =
        if dev_only  then "dev-only-deps", proj.Project.dev_only_deps
        else if test_dep then "test-deps",     proj.Project.test_deps
        else if dev      then "dev-deps",      proj.Project.dev_deps
        else                  "deps",          proj.Project.deps
      in
      (* Check for duplicates *)
      if List.mem_assoc name existing && not force then
        Error (Printf.sprintf
          "dependency '%s' already exists in [%s] (use --force to overwrite)"
          name section)
      else
      let resolved = match dep with
        | Project.RegistryDep _ ->
          Result.map (fun version -> Project.RegistryDep { version }) (ask_registry name)
        | _ -> Ok dep
      in
      match resolved with
      | Error msg -> Error msg
      | Ok dep ->
        (* Read the raw toml, insert the new dep line *)
        let toml_path = Filename.concat proj.Project.root "forge.toml" in
        let lock_path = Filename.concat proj.Project.root "forge.lock" in
        let text = Project.read_file toml_path in
        (* Kept so an add that fails or is refused can be undone exactly. *)
        let old_lock =
          if Sys.file_exists lock_path then Some (Project.read_file lock_path) else None in
        let lock_entries () =
          match Resolver_lockfile.read lock_path with
          | Ok (es, _) -> es
          | Error _ -> []
        in
        let before = lock_entries () in
        let write path contents =
          let oc = open_out_bin path in
          output_string oc contents;
          close_out oc
        in
        let undo () =
          write toml_path text;
          match old_lock with
          | Some l -> write lock_path l
          | None -> (try Sys.remove lock_path with Sys_error _ -> ())
        in
        (match replace_dep text ~section ~name ~dep with
         | Some text' ->
           write toml_path text';
           Printf.printf "changed %s in [%s]: %s\n%!" name section (dep_to_inline_toml dep)
         | None ->
           write toml_path (insert_dep_line text ~section ~name ~dep);
           Printf.printf "added %s to [%s]: %s\n%!" name section (dep_to_inline_toml dep));
        (* Run deps to install *)
        Printf.printf "resolving dependencies...\n%!";
        match Cmd_deps.run () with
        | Ok ()  ->
          (* The new dependency is in place but not yet kept: check what it
             asks for first. The added name is always analyzed, even when
             its lock entry is unchanged (re-adding with --force). *)
          let touched =
            Cmd_audit.touched_entries ~before ~after:(lock_entries ())
            |> fun l -> if List.mem name l then l else List.sort compare (name :: l)
          in
          (match
             Result.bind (Project.load ())
               (Cmd_audit.gate_dependency_change ~on_refused:Cmd_audit_paths.explain_refusal
                  ~on_accepted:(fun only -> Cmd_audit_paths.record ~only ()) ~accept:accept_caps ~touched)
           with
           | Ok () ->
             Printf.printf "done.\n%!";
             Ok ()
           | Error msg ->
             undo ();
             Error msg)
        | Error msg ->
          undo ();
          Error (Printf.sprintf "%s\n`%s` was not added; forge.toml is as it was." msg name)
