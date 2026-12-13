(** Inspect published releases without running their code or touching a project. *)

module Registry = Registry_query
module Json = Yojson.Safe
module Field = Yojson.Safe.Util
module Lattice = March_caps.Cap_lattice
module Names = Map.Make (String)

let ( let* ) = Result.bind

type release = {
  version : string;
  checksum : string;
  requirements : Json.t Names.t;
  evidence : Json.t;
}

let list xs = `List xs
let string s = `String s
let strings xs = list (List.map string xs)
let object_ fields = `Assoc fields
let field = Field.member

let alnum = function 'a'..'z' | 'A'..'Z' | '0'..'9' -> true | _ -> false

let valid_package name =
  let len = String.length name in
  let letter_or_digit = function 'a'..'z' | '0'..'9' -> true | _ -> false in
  len >= 3 && len <= 40 && letter_or_digit name.[0]
  && letter_or_digit name.[len - 1]
  && String.for_all (fun c -> c = '-' || letter_or_digit c) name

let valid_version version =
  let digits s = s <> "" && String.for_all (function '0'..'9' -> true | _ -> false) s in
  String.length version <= 64
  && String.for_all (fun c -> c = '+' || c = '-' || c = '.' || alnum c) version
  && match String.split_on_char '.' version with
     | major :: minor :: patch :: _ ->
         let patch = List.hd (String.split_on_char '-' (List.hd (String.split_on_char '+' patch))) in
         digits major && digits minor && digits patch
     | _ -> false

let coordinates spec =
  match String.split_on_char '@' spec with
  | [name; version] when valid_package name && valid_version version -> Ok (name, version)
  | _ -> Error "use a published release coordinate of the form package@version"

let parse_release ~version body =
  try
    let data = Json.from_string body in
    let registry_version = field "version" data |> Field.to_string in
    let checksum = field "checksum" data |> Field.to_string in
    if registry_version <> version then Error "registry returned a different release version"
    else match Tarball_cache.hex_of_checksum checksum with
    | None -> Error "registry release metadata has no valid SHA-256 checksum"
    | Some checksum ->
        let requirements =
          field "requirements" data |> Field.to_list
          |> List.fold_left (fun acc req ->
              let name = field "name" req |> Field.to_string in
              let requirement = field "requirement" req |> Field.to_string in
              let optional = field "optional" req |> Field.to_bool in
              Names.add name (object_ ["requirement", string requirement; "optional", `Bool optional]) acc)
            Names.empty
        in
        Ok { version; checksum; requirements; evidence = field "capability_audit" data }
  with Yojson.Json_error _ | Field.Type_error _ ->
    Error "registry returned malformed release metadata"

let caps = function
  | `Assoc _ as evidence ->
      (match field "capabilities" evidence with `List caps -> caps | _ -> [])
  | _ -> []

let source = function
  | `Assoc _ as evidence ->
      (match field "source" evidence with `String s -> s | _ -> "unknown")
  | _ -> "unknown"

let scanned evidence =
  List.mem (source evidence) ["scan"; "scan-nosites"; "attested"]

let flag key cap = field key cap = `Bool true

let declared cap =
  flag "declared" cap
  && match field "modules" cap with `List (_ :: _) -> true | _ -> false

let cap_names select evidence =
  caps evidence |> List.filter_map (fun cap ->
    match cap with
    | `Assoc _ when select cap ->
        (match field "name" cap with `String name -> Some name | _ -> None)
    | _ -> None)
  |> List.sort_uniq String.compare

let added_authority ~before ~after =
  Lattice.normalize after
  |> List.filter (fun cap -> not (List.exists (fun old -> Lattice.cap_subsumes old cap) before))

let compare_caps select before after =
  let before = cap_names select before and after = cap_names select after in
  object_ [
    "added", strings (added_authority ~before ~after);
    "removed", strings (added_authority ~before:after ~after:before);
  ]

let authority_changes before after =
  let comparable available select =
    if available before && available after then compare_caps select before after else `Null
  in
  let attested e = source e = "attested" in
  object_ [
    "declared", comparable scanned declared;
    "publisher_inferred", comparable attested (flag "inferred");
  ]

let requirement_changes before after =
  Names.merge (fun name old current ->
    if old = current then None else
      Some (object_ [
        "name", string name;
        "before", Option.value ~default:`Null old;
        "after", Option.value ~default:`Null current;
      ]))
    before after
  |> Names.bindings |> List.map snd |> list

let release_json ~verified release =
  let foreign = cap_names (fun c ->
    field "kind" c = string "ffi"
    || match field "name" c with
       | `String name -> Lattice.cap_subsumes "IO.Foreign" name
       | _ -> false) release.evidence in
  object_ [
    "version", string release.version;
    "sha256", string release.checksum;
    "download_verified", `Bool verified;
    "requirements", object_ (Names.bindings release.requirements);
    "capability_evidence", release.evidence;
    "foreign_capabilities", strings foreign;
  ]

let report ~name ~release ~against ~verified ~diff =
  let changes = match against with
    | None -> `Null
    | Some older -> object_ [
        "authority", authority_changes older.evidence release.evidence;
        "requirements", requirement_changes older.requirements release.requirements;
      ]
  in
  object_ [
    "schema_version", `Int 1;
    "package", string name;
    "coverage", string "source_only";
    "release", release_json ~verified release;
    "against", Option.fold ~none:`Null ~some:(release_json ~verified) against;
    "changes", changes;
    "code_diff", Option.fold ~none:`Null ~some:string diff;
  ]

let safe_text s =
  if Unix.isatty Unix.stdout then
    String.to_seq s |> Seq.map (fun c ->
      if (Char.code c < 32 && c <> '\n' && c <> '\t') || c = '\127'
      then '?' else c) |> String.of_seq
  else s

let print_report ~name ~release ~against ~verified ~diff =
  let as_text j = Json.to_string j |> safe_text in
  Printf.printf "%s@%s\nSHA-256 %s%s\n" name release.version release.checksum
    (if verified then " (download verified)" else "");
  begin match source release.evidence with
  | "attested" -> print_endline "Evidence: registry declarations and publisher-supplied compiler inference"
  | "scan" | "scan-nosites" -> print_endline "Evidence: registry declarations only"
  | _ -> print_endline "Evidence: capability scan unavailable"
  end;
  print_endline "Coverage: release source evidence; foreign code and built binaries are outside this audit";
  let text_field key json =
    match field key json with `String text -> safe_text text | _ -> "?"
  in
  List.iter (function
    | `Assoc _ as cap ->
        let modules = match field "modules" cap with
          | `List mods -> List.filter_map (function
              | `String name -> Some (safe_text name) | _ -> None) mods
          | _ -> []
        in
        let origins =
          List.filter_map Fun.id [
            (if declared cap then Some "registry declaration"
             else if flag "declared" cap then Some "covered by a registry declaration" else None);
            (if flag "inferred" cap then Some "publisher inference" else None);
            (if field "kind" cap = string "ffi" then Some "foreign code" else None);
          ]
        in
        Printf.printf "  %s%s%s\n" (text_field "name" cap)
          (if origins = [] then "" else " (" ^ String.concat ", " origins ^ ")")
          (if modules = [] then "" else " in " ^ String.concat ", " modules);
        (match field "sites" cap with
         | `List sites ->
             List.iter (function
               | `Assoc _ as site -> Printf.printf "    %s:%s\n"
                   (text_field "path" site) (as_text (field "line" site))
               | _ -> ()) sites
         | _ -> ())
    | _ -> ()) (caps release.evidence);
  begin match against with
  | None -> Printf.printf "Dependency requirements: %s\n"
              (as_text (object_ (Names.bindings release.requirements)))
  | Some before ->
      Printf.printf "Compared with %s@%s\nSHA-256 %s%s\n"
        name before.version before.checksum (if verified then " (download verified)" else "");
      let changes = authority_changes before.evidence release.evidence in
      List.iter (fun (key, label) ->
        match field key changes with
        | `Null -> Printf.printf "  %s: comparison unavailable\n" label
        | delta -> Printf.printf "  %s: added %s, removed %s\n" label
                     (as_text (field "added" delta)) (as_text (field "removed" delta)))
        ["declared", "Registry declarations"; "publisher_inferred", "Publisher inference"];
      Printf.printf "Dependency changes: %s\n"
        (as_text (requirement_changes before.requirements release.requirements))
  end;
  Option.iter (fun diff ->
    if diff = "" then print_endline "Code diff: no changes"
    else (print_endline "Code diff"; print_string (safe_text diff))) diff

let fetch ~binary ~url ~out =
  Registry.fetch_with_stdout ~stdout:Unix.stderr ~binary ~url ~out

let fetch_release ~binary ~registry ~scratch name version =
  let path = Filename.concat scratch "release.json" in
  let url = Registry.metadata_url ~base:registry name ^ "/releases/" ^ version in
  let* () = fetch ~binary ~url ~out:path in
  parse_release ~version (Project.read_file path)

let download ~binary ~registry ~scratch ~name release =
  let path = Filename.concat scratch (release.version ^ ".tar.gz") in
  let url = Dep_refetch.download_url ~base:registry name release.version in
  let* () = fetch ~binary ~url ~out:path in
  let actual = Tarball_cache.sha256_file path in
  if actual = release.checksum then Ok path
  else Error (Printf.sprintf "%s@%s checksum mismatch (expected %s, got %s)"
                name release.version release.checksum actual)

let max_archive_bytes = 64 * 1024 * 1024

let inflate ~archive ~out =
  let pipe = Unix.open_process_args_in "gzip" [|"gzip"; "-dc"; archive|] in
  let status = ref (Unix.WEXITED 1) in
  let within_limit =
    Fun.protect ~finally:(fun () -> status := Unix.close_process_in pipe) (fun () ->
      Out_channel.with_open_bin out (fun output ->
        let buffer = Bytes.create 65536 in
        let rec copy remaining =
          let count = input pipe buffer 0 (min (Bytes.length buffer) (remaining + 1)) in
          if count = 0 then true
          else if count > remaining then false
          else (Out_channel.output output buffer 0 count; copy (remaining - count))
        in
        copy max_archive_bytes))
  in
  if not within_limit then Error "release archive exceeds the 64 MiB expanded size limit for code diffs"
  else if !status <> Unix.WEXITED 0 then Error "could not decompress release archive"
  else Ok ()

let extract ~scratch ~label archive =
  let tar = Filename.concat scratch (label ^ ".tar") in
  let unpacked = Filename.concat scratch (label ^ ".unpacked") in
  let dest = Filename.concat scratch label in
  let* () = inflate ~archive ~out:tar in
  Unix.mkdir unpacked 0o700;
  let args = [|"tar"; "-xf"; tar; "-C"; unpacked;
               "--no-same-owner"; "--no-same-permissions"; "--keep-old-files"|] in
  (* No absolute-path mode, owner restoration, or overwrites in this private
     directory. Git reads link targets as text and does not follow symlinks. *)
  let pid = Unix.create_process "tar" args Unix.stdin Unix.stderr Unix.stderr in
  match snd (Unix.waitpid [] pid) with
  | Unix.WEXITED 0 ->
      let rec within_size path remaining =
        let info = Unix.lstat path in
        match info.Unix.st_kind with
        | Unix.S_REG -> remaining - info.st_size
        | Unix.S_DIR ->
            Sys.readdir path |> Array.fold_left (fun left entry ->
              if left < 0 then left else within_size (Filename.concat path entry) left) remaining
        | Unix.S_LNK -> remaining
        | _ -> -1
      in
      let kind path =
        try Some (Unix.lstat path).Unix.st_kind with Unix.Unix_error (Unix.ENOENT, _, _) -> None
      in
      let has_manifest dir = kind (Filename.concat dir "forge.toml") = Some Unix.S_REG in
      let roots =
        if has_manifest unpacked then [unpacked]
        else Sys.readdir unpacked |> Array.to_list
             |> List.map (Filename.concat unpacked)
             |> List.filter (fun dir -> kind dir = Some Unix.S_DIR && has_manifest dir)
      in
      if within_size unpacked max_archive_bytes < 0 then Error "unsupported or oversized files in release archive"
      else begin match roots with
        | [root] -> Unix.rename root dest; Ok ()
        | _ -> Error "release archive has no unambiguous forge.toml root"
      end
  | _ -> Error "could not read the published source archive"

let code_diff ~scratch ~before ~after =
  let* () = extract ~scratch ~label:"old" before in
  let* () = extract ~scratch ~label:"new" after in
  let args = [|"git"; "-C"; scratch; "diff"; "--no-index"; "--no-ext-diff"; "--no-textconv";
               "--no-color"; "--no-renames"; "--no-relative"; "--"; "old"; "new"|] in
  let env = Unix.environment () |> Array.to_list
            |> List.filter (fun entry -> not (String.starts_with ~prefix:"GIT_" entry)) in
  let env = Array.of_list ("GIT_CONFIG_NOSYSTEM=1" :: "GIT_CONFIG_GLOBAL=/dev/null" :: env) in
  let diff_file = Filename.concat scratch "code.diff" in
  let status = Out_channel.with_open_bin diff_file (fun output ->
    let pid = Unix.create_process_env "git" args env Unix.stdin
                (Unix.descr_of_out_channel output) Unix.stderr in
    snd (Unix.waitpid [] pid))
  in
  match status with
  | Unix.WEXITED (0 | 1) -> Ok (Project.read_file diff_file)
  | _ -> Error "could not compare the published source archives"

let run ~spec ~against ~registry ~insecure ~verify_download ~with_diff ~json =
  let* (name, version) = coordinates spec in
  let* () = match against with
    | Some older when not (valid_version older) -> Error "--against requires a published version"
    | Some older when older = version -> Error "--against must name a different version"
    | None when with_diff -> Error "--code-diff requires --against VERSION"
    | _ -> Ok ()
  in
  let* () = Registry_client.validate_registry_url ~registry ~insecure in
  let* binary = Registry.compile_client ~quiet:true () in
  Fun.protect ~finally:(fun () -> try Sys.remove binary with Sys_error _ -> ()) @@ fun () ->
  try
    let scratch = Filename.temp_dir "forge_audit_" "" in
    Fun.protect ~finally:(fun () -> Offline_deps.rm_rf scratch) @@ fun () ->
    let get = fetch_release ~binary ~registry ~scratch name in
    let* release = get version in
    let* older = match against with
      | None -> Ok None
      | Some v -> Result.map Option.some (get v)
    in
    let verified = verify_download || with_diff in
    let* diff =
      if not verified then Ok None
      else
        let download = download ~binary ~registry ~scratch ~name in
        let* after = download release in
        match older with
        | None -> Ok None
        | Some before ->
            let* before = download before in
            if with_diff then Result.map Option.some (code_diff ~scratch ~before ~after)
            else Ok None
    in
    if json then print_endline (Json.pretty_to_string (report ~name ~release ~against:older ~verified ~diff))
    else print_report ~name ~release ~against:older ~verified ~diff;
    Ok ()
  with
  | Sys_error message -> Error message
  | Unix.Unix_error (error, cmd, _) -> Error (cmd ^ ": " ^ Unix.error_message error)
