(** forge outdated — report dependencies that have a newer version available.

    Reads forge.lock for each dependency's currently-locked version, queries the
    registry (FORGE_REGISTRY / forgepm.org) for its available versions, and
    reports which REGISTRY deps have a newer non-retired release.  Git/path deps
    track a branch or commit and carry no semver version, so they are listed for
    reference (with their short commit) but never flagged as outdated.

    For each outdated registry dep it also previews what the upgrade would ask
    for: the newer release's tarball is fetched (through the same verified
    tarball cache `forge deps` uses), extracted to a scratch directory, and
    its capability set compared with the reviewed one -- its forge.caps.lock
    entry, or the installed copy's set when there is no baseline -- in the
    mode the baseline was recorded in.

    Under the table comes what holds each outdated dependency back: whose
    requirement does not allow the newest release, and whether a newer
    release of that package would.  Those answers are Datalog rules in
    forge/march/outdated.march; without the forge-march program only the
    table is printed. *)

module RV = Resolver_version
module RQ = Registry_query
module LF = Resolver_lockfile

type status =
  | Up_to_date
  | Outdated of string            (* newest available version *)
  | Not_versioned                 (* git/path dep — no semver to compare *)
  | Fetch_failed of string        (* registry unreachable / parse error *)

let is_pre vs = match RV.parse vs with Ok v -> v.RV.pre <> [] | Error _ -> false

(** Newest non-retired, parseable version in [versions], by semver order.  A
    pre-release only when [pre] is set or there is nothing else: no ordinary
    requirement selects one ({!Resolver_constraint.satisfies}).
    Pure — the core comparison logic, unit-tested independently of the network. *)
let pick_latest ?(pre = false) (versions : RQ.reg_version list) : string option =
  let live = List.filter (fun (v : RQ.reg_version) -> not v.RQ.rv_retired) versions in
  let stable = List.filter (fun (v : RQ.reg_version) -> not (is_pre v.RQ.rv_version)) live in
  let comparable v = Result.is_ok (RV.parse v.RQ.rv_version) in
  (if pre || not (List.exists comparable stable) then live else stable)
  |> List.filter_map (fun (v : RQ.reg_version) ->
       match RV.parse v.RQ.rv_version with Ok _ -> Some v.RQ.rv_version | Error _ -> None)
  |> List.fold_left (fun acc vs ->
       match acc with
       | None -> Some vs
       | Some best ->
         (match RV.parse best, RV.parse vs with
          | Ok b, Ok c -> if RV.compare c b > 0 then Some vs else acc
          | _ -> acc)) None

(** Compare the locked [current] version against the registry [versions]. Pure. *)
let classify_registry ~current (versions : RQ.reg_version list) : status =
  match pick_latest ~pre:(is_pre current) versions with
  | None -> Fetch_failed "no comparable versions in registry metadata"
  | Some latest ->
    (match RV.parse current, RV.parse latest with
     | Ok c, Ok l -> if RV.compare l c > 0 then Outdated latest else Up_to_date
     | _ -> Up_to_date)

(** Build one report row for a lock entry.  [binary] is the compiled registry
    client (unused for git/path deps). *)
let entry_row ?(caps_line = fun _ _ -> None) ~binary ~registry (e : LF.entry) =
  match e.LF.version with
  | Some current ->
    (match RQ.available_versions ~binary ~registry e.LF.name with
     | Error msg -> (e.LF.name, current, Fetch_failed msg, None)
     | Ok versions ->
       let st = classify_registry ~current versions in
       let line = match st with
         | Outdated latest -> caps_line latest versions
         | _ -> None in
       (e.LF.name, current, st, line))
  | None ->
    let cur = match e.LF.commit with
      | Some c when String.length c >= 7 -> String.sub c 0 7
      | Some c -> c
      | None -> "-" in
    (e.LF.name, cur, Not_versioned, None)

(** What upgrading to a newer release asks for, as the text printed under
    its row. [tree] fetches and extracts that release, returning its
    directory; it is only called when there is something to compare with.
    Separated from the registry plumbing so it can be tested on a local tree. *)
let upgrade_caps_line ~inferred ~(before : string list option)
    ~(tree : unit -> (string, string) result) : string =
  match before with
  | None -> "caps: not compared (current set unknown; run `forge audit`)"
  | Some before ->
    (match tree () with
     | Error e -> Printf.sprintf "caps: unknown (%s)" e
     | Ok dir ->
       (match Cmd_audit.caps_of_tree ~inferred dir with
        | Error e ->
          let first = List.hd (String.split_on_char '\n' (String.trim e)) in
          Printf.sprintf "caps: unknown (%s)" first
        | Ok after ->
          (match Cmd_audit.upgrade_caps_note ~before ~after with
           | None -> "caps: no new capabilities"
           | Some note ->
             Printf.sprintf "caps: %s -- `forge audit` will fail after this \
                             upgrade until it is reviewed and recorded" note)))

(** Download (or reuse the cached tarball of) [name] [version] and extract it
    into a fresh scratch directory under [scratch]. *)
let fetch_release ~binary ~registry ~scratch ~name ~version
    (versions : RQ.reg_version list) : (string, string) result =
  match List.find_opt (fun (v : RQ.reg_version) -> v.RQ.rv_version = version) versions with
  | None -> Error "release not in registry metadata"
  | Some rv ->
    (match
       Dep_refetch.cached_or_download ~binary ~base:registry ~name ~vstr:version
         ~expected_cs:rv.RQ.rv_checksum ()
     with
     | Error e -> Error e
     | Ok tarball ->
       let dest = Filename.concat scratch (name ^ "-" ^ version) in
       if Offline_deps.extract ~tarball ~dest = 0 then Ok dest
       else Error "could not extract the release tarball")

let status_string = function
  | Up_to_date        -> "up to date"
  | Outdated l        -> Printf.sprintf "OUTDATED -> %s" l
  | Not_versioned     -> "git/path (not version-tracked)"
  | Fetch_failed m    -> Printf.sprintf "unknown (%s)" m

(** What forge/march/outdated.march reads; its header has the format.
    [next] unpacks a release.  It is asked only for an outdated package that
    itself asks for an outdated one: no other release can matter. *)
let facts_text ~proj ~(entries : LF.entry list) ~status_of ~releases_of ~next : string =
  let b = Buffer.create 1024 in
  let line fields = Buffer.add_string b (String.concat "\t" fields ^ "\n") in
  let versioned = List.filter_map (fun (e : LF.entry) -> Option.map (fun v -> (e.LF.name, v)) e.LF.version) entries in
  let is_outdated n = match status_of n with Some (Outdated _) -> true | _ -> false in
  let coords = Project.dep_coords ~project_root:proj.Project.root in
  let asks_for_outdated name =
    match Project.dep_cache_dir ~coords ~strict_locked:true name with
    | None -> false
    | Some dir ->
      (match Project.load_from_dir dir with
       | Ok p -> List.exists (fun (n, _) -> is_outdated n) p.Project.deps
       | Error _ -> false)
  in
  List.iter (fun (name, v) ->
      let status = status_of name in
      line [ "locked"; name; v ];
      (* Not asked a second time when it did not answer the first. *)
      (match status with
       | Some (Fetch_failed _) | None -> ()
       | _ ->
         List.iter (fun (r : RQ.reg_version) ->
             if not r.RQ.rv_retired then line [ "release"; name; r.RQ.rv_version ])
           (releases_of name));
      match status with
      | Some (Outdated latest) ->
        line [ "outdated"; name; latest ];
        if asks_for_outdated name then
          (match next name latest with
           | Ok dir -> line [ "next"; name; latest; dir ]
           | Error _ -> ())
      | Some (Fetch_failed _) -> line [ "unknown"; name ]
      | _ -> ()) versioned;
  Buffer.contents b

(** Print what holds the outdated ones back: the exit status of the forge-march
    program, or [None] when there is none. *)
let explain text : int option =
  let file = Filename.temp_file "forge-outdated" ".facts" in
  Fun.protect ~finally:(fun () -> try Sys.remove file with Sys_error _ -> ()) (fun () ->
      Out_channel.with_open_bin file (fun oc -> output_string oc text);
      March_program.run [ "outdated"; file ])

let run () =
  (* Asking the registry what is newer is the whole command, so offline it
     refuses up front — before reading the lockfile, and in particular before
     [RQ.compile_client] would spend a `march --compile` getting there. *)
  match
    Net_gate.permit ~what:"check for newer dependency versions"
      ~remedy:"`forge outdated` has no offline mode: it asks the registry what \
               has been published since forge.lock was written."
  with
  | Error e -> Error e
  | Ok () ->
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    let lock_path = Filename.concat proj.Project.root "forge.lock" in
    (match LF.read lock_path with
     | Error e -> Error (Printf.sprintf "%s — run `forge deps` first" e)
     | Ok ([], _) ->
       print_endline "No dependencies in forge.lock.";
       Ok ()
     | Ok (entries, _manifest_hash) ->
       let registry = RQ.registry_base_url () in
       let has_reg = List.exists (fun (e : LF.entry) -> e.LF.version <> None) entries in
       let binary_res = if has_reg then RQ.compile_client () else Ok "" in
       (match binary_res with
        | Error e -> Error (Printf.sprintf "registry client: %s" e)
        | Ok binary ->
          if has_reg then
            RQ.prefetch_versions ~binary ~registry
              (List.filter_map (fun (e : LF.entry) ->
                   Option.map (fun _ -> e.LF.name) e.LF.version) entries);
          (
              let inferred =
                Cmd_audit.baseline_inferred
                  (Cmd_audit.baseline_path proj.Project.root) in
              let scratch = Filename.temp_dir "forge_outdated_" "" in
              Fun.protect ~finally:(fun () -> Offline_deps.rm_rf scratch) @@ fun () ->
              (* One download of a release, whoever asks for it. *)
              let fetched = Hashtbl.create 8 in
              let release_tree name version versions =
                match Hashtbl.find_opt fetched (name, version) with
                | Some r -> r
                | None ->
                  let r = fetch_release ~binary ~registry ~scratch ~name ~version versions in
                  Hashtbl.replace fetched (name, version) r;
                  r
              in
              let releases_of name =
                match RQ.available_versions ~binary ~registry name with
                | Ok vs -> vs
                | Error _ -> [] in
              let caps_line (e : LF.entry) latest versions =
                Some
                  (upgrade_caps_line ~inferred
                     ~before:(Cmd_audit.current_caps ~inferred proj e.LF.name)
                     ~tree:(fun () -> release_tree e.LF.name latest versions))
              in
              let rows =
                List.map (fun e -> entry_row ~caps_line:(caps_line e) ~binary ~registry e)
                  entries in
              let name_w = List.fold_left (fun m (n,_,_,_) -> max m (String.length n)) 4 rows in
              let cur_w  = List.fold_left (fun m (_,c,_,_) -> max m (String.length c)) 7 rows in
              Printf.printf "%-*s  %-*s  %s\n" name_w "NAME" cur_w "CURRENT" "STATUS";
              let n_outdated = ref 0 in
              List.iter (fun (n, c, st, line) ->
                  (match st with Outdated _ -> incr n_outdated | _ -> ());
                  Printf.printf "%-*s  %-*s  %s\n" name_w n cur_w c (status_string st);
                  Option.iter (fun l -> Printf.printf "%-*s  %s\n" (name_w + cur_w + 2) "" l) line)
                rows;
              let status_of name =
                List.find_map (fun (n, _, st, _) -> if n = name then Some st else None) rows in
              let explained =
                if not has_reg then None
                else
                  explain
                    (facts_text ~proj ~entries ~status_of ~releases_of
                       ~next:(fun name v -> release_tree name v (releases_of name))) in
              match explained with
              | Some 0 -> Ok ()
              | Some status ->
                (* The program has printed its error; [exit] skips the cleanup above. *)
                Offline_deps.rm_rf scratch;
                exit status
              | None ->
              if !n_outdated = 0 then
                print_endline "\nAll registry dependencies are up to date."
              else
                Printf.printf
                  "\n%d dependenc%s outdated. Update the version in forge.toml, then run `forge deps` to upgrade.\n"
                  !n_outdated (if !n_outdated = 1 then "y is" else "ies are");
              Ok ())))
