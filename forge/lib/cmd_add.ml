(** forge add — add a dependency to forge.toml

    Usage:
      forge add <name> --git <url> [--tag v1.0 | --branch main | --rev abc123]
      forge add <name> --path ../local-lib
      forge add <name>                          (registry: the newest stable release that fits)
      forge add <name>@<requirement>            (registry: a release of your choice)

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
(*  An entry that is there already (--force)                          *)
(* ------------------------------------------------------------------ *)

let toml_string s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter (fun c -> if c = '\\' || c = '"' then Buffer.add_char b '\\'; Buffer.add_char b c) s;
  Buffer.add_char b '"';
  Buffer.contents b

(** The new entry, with the `grant` of the old one. *)
let with_grant entry (old : Toml.value) =
  match old with
  | Toml.InlineTable pairs ->
    (match List.assoc_opt "grant" pairs with
     | Some (Toml.Array items) ->
       let caps = List.filter_map (function Toml.Str s -> Some (toml_string s) | _ -> None) items in
       String.sub entry 0 (String.length entry - 2) ^ ", grant = [" ^ String.concat ", " caps ^ "] }"
     | _ -> entry)
  | _ -> entry

(** The manifest with the entry of [name] in [section] replaced by one for
    [dep]; its `grant` stays.  An entry that is not one line is left to the
    author. *)
let replace_entry text ~section ~name ~dep : (string, string) result =
  let by_hand = Printf.sprintf "[%s] has '%s' on more than one line: edit forge.toml yourself" section name in
  let entry =
    match Toml.parse_located text with
    | Error _ -> None
    | Ok doc ->
      List.find_map (fun (s : Toml.located_section) ->
          if s.sec_name = section then Toml.find_at s name else None) doc.Toml.located in
  match entry with
  | None -> Error by_hand
  | Some (old, n) ->
    let line = name ^ " = " ^ with_grant (dep_to_inline_toml dep) old in
    let edited =
      String.concat "\n" (List.mapi (fun i l -> if i = n - 1 then line else l) (String.split_on_char '\n' text)) in
    (match Toml.parse_located edited with Ok _ -> Ok edited | Error _ -> Error by_hand)

(* ------------------------------------------------------------------ *)
(*  Which release                                                      *)
(* ------------------------------------------------------------------ *)

module RQ = Registry_query
module RV = Resolver_version
module VC = Resolver_constraint

(** A requirement on the package that is there already. *)
type need = { who : string; want : string }

let allows want v = match VC.parse want with Ok c -> VC.satisfies v c | Error _ -> true

let newest = function
  | [] -> None
  | v :: vs -> Some (List.fold_left (fun best v -> if RV.compare v best > 0 then v else best) v vs)

(** `~> 1.2`, unless `forge deps` would then take another release. *)
let requirement ~stable (chosen : RV.t) =
  let exact = RV.to_string chosen in
  let takes_it want =
    match newest (List.filter (allows want) stable) with Some v -> RV.compare v chosen = 0 | None -> false in
  let minor = Printf.sprintf "~> %d.%d" chosen.RV.major chosen.RV.minor in
  if takes_it minor then minor else if takes_it ("~> " ^ exact) then "~> " ^ exact else exact

let told needs = String.concat ", " (List.map (fun n -> n.who ^ " asks for " ^ n.want) needs)

(** The requirement to write for [name], given its releases and what is asked
    of it already: the newest stable release that fits.  With it, what to say
    when that is not the newest one. *)
let choose ~name ~(needs : need list) (versions : RQ.reg_version list) : (string * string option, string) result =
  let live =
    List.filter_map (fun (v : RQ.reg_version) ->
        if v.RQ.rv_retired then None else Result.to_option (RV.parse v.RQ.rv_version)) versions in
  let stable = List.filter (fun v -> v.RV.pre = []) live in
  let example v = Printf.sprintf "name one, as in `forge add %s@%s`" name (RV.to_string v) in
  match newest stable, newest live with
  | None, None -> Error (Printf.sprintf "the registry lists no release of `%s`" name)
  | None, Some pre -> Error (Printf.sprintf "`%s` has no stable release; %s" name (example pre))
  | Some top, _ ->
    let refusing v = List.filter (fun n -> not (allows n.want v)) needs in
    match newest (List.filter (fun v -> refusing v = []) stable) with
    | None ->
      Error (Printf.sprintf "no stable release of `%s` fits what is asked of it already (%s); %s" name (told needs) (example top))
    | Some v ->
      Ok (requirement ~stable v,
          if RV.compare v top = 0 then None
          else Some (Printf.sprintf "%s %s is the newest release, but %s" name (RV.to_string top) (told (refusing top))))

(** Is there a release for a requirement the user wrote? *)
let check_wanted ~name ~want (versions : RQ.reg_version list) : (string, string) result =
  match VC.parse want with
  | Error e -> Error (Printf.sprintf "%s: invalid version requirement \"%s\": %s" name want e)
  | Ok c ->
    let fits (v : RQ.reg_version) =
      (not v.RQ.rv_retired) && (match RV.parse v.RQ.rv_version with Ok v -> VC.satisfies v c | Error _ -> false) in
    if List.exists fits versions then Ok want
    else Error (Printf.sprintf "no release of `%s` fits %s" name want)

(** What the other sections of forge.toml and the installed packages ask of [name]. *)
let needs_of (proj : Project.project) ~section ~name : need list =
  let needs_in who deps =
    List.filter_map (function
        | n, Project.RegistryDep { version } when n = name -> Some { who; want = version }
        | _ -> None) deps in
  let sections =
    Project.[ ("deps", proj.deps); ("dev-deps", proj.dev_deps); ("dev-only-deps", proj.dev_only_deps); ("test-deps", proj.test_deps) ] in
  let own = List.concat_map (fun (title, deps) -> if title = section then [] else needs_in ("[" ^ title ^ "]") deps) sections in
  let coords = Project.dep_coords ~project_root:proj.Project.root in
  let below =
    Project.quietly @@ fun () ->
    Cmd_build.collect_transitive_deps ~coords (Hashtbl.create 16) (proj.Project.root, List.concat_map snd sections)
    |> List.concat_map (fun (root, n, dep) ->
        match Cmd_build.installed_dep_root ~coords ~root (n, dep) with
        | None -> []
        | Some dir -> (match Project.load_from_dir dir with Ok p -> needs_in n p.Project.deps | Error _ -> [])) in
  own @ below

(** The registry requirement to write, and what to say about it. *)
let registry_requirement proj ~section ~name ~want : (string, string) result =
  let ( let* ) = Result.bind in
  let* binary = RQ.compile_client () in
  let* versions =
    RQ.available_versions ~binary ~registry:(RQ.registry_base_url ()) name
    |> Result.map_error (fun e -> name ^ ": " ^ e) in
  (* `forge deps` asks again, like the March program. *)
  RQ.forget ();
  match want with
  | Some want -> check_wanted ~name ~want versions
  | None ->
    let* requirement, said = choose ~name ~needs:(needs_of proj ~section ~name) versions in
    Option.iter print_endline said;
    Ok requirement

(* ------------------------------------------------------------------ *)
(*  Main command                                                       *)
(* ------------------------------------------------------------------ *)

let run ?(accept_caps = false) ?want ~name ~git ~tag ~branch ~rev ~path ~dev ~dev_only ~test_dep ~force () =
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
        (* The version is chosen below, once the section is known to be free. *)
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
      let exists = List.mem_assoc name existing in
      if exists && not force then
        Error (Printf.sprintf
          "dependency '%s' already exists in [%s] (use --force to overwrite)"
          name section)
      else
        let ( let* ) = Result.bind in
        let* dep =
          match dep with
          | Project.RegistryDep _ ->
            Result.map (fun version -> Project.RegistryDep { version }) (registry_requirement proj ~section ~name ~want)
          | _ -> Ok dep in
      begin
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
        let* text' =
          if exists then replace_entry text ~section ~name ~dep else Ok (insert_dep_line text ~section ~name ~dep) in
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
             undo ();
             Error msg)
        | Error msg ->
          undo ();
          Error (Printf.sprintf "%s\n`%s` was not added; forge.toml is as it was." msg name)
      end
