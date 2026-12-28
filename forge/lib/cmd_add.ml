(** forge add — add a dependency to forge.toml

    Usage:
      forge add <name> --git <url> [--tag v1.0 | --branch main | --rev abc123]
      forge add <name> --path ../local-lib
      forge add <name>                          (registry dep, placeholder)

    Textually appends to the [deps] (or [dev-deps]) section, preserving
    existing comments and formatting.  Then runs `forge deps` to resolve, and
    checks what the change asks for against forge.caps.lock
    ([Cmd_audit.gate_dependency_change]): a dependency that arrives or changes
    asking for capabilities the baseline does not grant is refused, and
    forge.toml and forge.lock are put back byte-for-byte, unless
    [accept_caps] (`--accept-caps`). *)

(* ------------------------------------------------------------------ *)
(*  Serialize a dep to an inline TOML table                           *)
(* ------------------------------------------------------------------ *)

let dep_to_inline_toml (dep : Project.dep) =
  match dep with
  | RegistryDep { version } ->
    Printf.sprintf "{ registry = \"forge\", version = \"%s\" }" version
  | GitTagDep { url; tag } ->
    Printf.sprintf "{ git = \"%s\", tag = \"%s\" }" url tag
  | GitBranchDep { url; branch } ->
    Printf.sprintf "{ git = \"%s\", branch = \"%s\" }" url branch
  | GitRevDep { url; rev } ->
    Printf.sprintf "{ git = \"%s\", rev = \"%s\" }" url rev
  | PathDep path ->
    Printf.sprintf "{ path = \"%s\" }" path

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
        Ok (Project.RegistryDep { version = "*" })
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
      else begin
        (* Read the raw toml, insert the new dep line *)
        let toml_path = Filename.concat proj.Project.root "forge.toml" in
        let lock_path = Filename.concat proj.Project.root "forge.lock" in
        let text = Project.read_file toml_path in
        (* Kept so a refused capability change can be undone exactly. *)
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
        let text' = insert_dep_line text ~section ~name ~dep in
        write toml_path text';
        Printf.printf "added %s to [%s]: %s\n%!" name section (dep_to_inline_toml dep);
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
             write toml_path text;
             (match old_lock with
              | Some l -> write lock_path l
              | None -> (try Sys.remove lock_path with Sys_error _ -> ()));
             Error msg)
        | Error msg ->
          Printf.eprintf "warning: dep resolution failed: %s\n%!" msg;
          Printf.printf "the entry was added to forge.toml — run `forge deps` to retry.\n%!";
          Ok ()
      end
