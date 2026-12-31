(** The whole of `forge search` but for which directories to look in: the
    cached index, the query and the output. `march search` runs it for the
    forge written in March (forge/march/cmd_search.march), and forge's own
    fallback calls it directly. *)

type query = {
  name : string;       (** each is "" when not asked for *)
  type_sig : string;
  doc : string;
  law : string;
  callers : string;
  limit : int;
  as_json : bool;
  plain : bool;
}

(* ── The cached index ─────────────────────────────────────────────────── *)

let read_file path =
  try Some (In_channel.with_open_bin path In_channel.input_all) with Sys_error _ -> None

let write_file path text =
  try Out_channel.with_open_bin path (fun oc -> output_string oc text) with Sys_error _ -> ()

let rec mkdir_p dir =
  if not (Sys.file_exists dir) then begin
    mkdir_p (Filename.dirname dir);
    try Sys.mkdir dir 0o755 with Sys_error _ -> ()
  end

let stamp_path cache = cache ^ ".stamp"

(** What an index is made of: the format, and the path, size and time of every
    file it reads. An index whose stamp is another one is out of date: a
    dependency was added or updated, or this is another toolchain. *)
let stamp ~(dirs : string list) : string =
  let b = Buffer.create 4096 in
  let look dir =
    match Sys.readdir dir with
    | exception Sys_error _ -> ()
    | names ->
      Array.sort compare names;
      Array.iter (fun name ->
          if Filename.check_suffix name ".march" then
            let path = Filename.concat dir name in
            match Unix.stat path with
            | st -> Printf.bprintf b "%s %d %.6f\n" path st.Unix.st_size st.Unix.st_mtime
            | exception Unix.Unix_error _ -> ())
        names
  in
  List.iter look (Option.to_list (Search.find_stdlib_dir ()) @ dirs);
  Printf.sprintf "%d %s\n" Search.current_index_version (Digest.to_hex (Digest.string (Buffer.contents b)))

let save ~dirs ~cache idx =
  mkdir_p (Filename.dirname cache);
  write_file cache (Search.index_to_json idx);
  write_file (stamp_path cache) (stamp ~dirs)

let build ~dirs =
  let stdlib = Search.build_stdlib_index () in
  if dirs = [] then stdlib else Search.merge_indices stdlib (Search.build_index_from_dirs dirs)

(** The index over the stdlib and [dirs]: the one in [cache] when it is of
    these files, else a new one, which is kept there. *)
let load_or_build ~(dirs : string list) ~(cache : string) : Search.index =
  let kept =
    if read_file (stamp_path cache) <> Some (stamp ~dirs) then None
    else
      match Option.map Search.index_from_json (read_file cache) with
      | Some idx when idx.Search.version = Search.current_index_version -> Some idx
      | Some _ | None -> None
      | exception _ -> None
  in
  match kept with
  | Some idx -> idx
  | None ->
    let idx = build ~dirs in
    save ~dirs ~cache idx;
    idx

(* ── The query ────────────────────────────────────────────────────────── *)

let take n xs = if n > 0 then List.filteri (fun i _ -> i < n) xs else xs

let print_json items =
  print_string (Yojson.Basic.pretty_to_string (`List items));
  print_newline ()

(** Answer [q]. [Error] for a type that cannot be read. *)
let run ~dirs ~cache ~rebuild (q : query) : (unit, string) result =
  if rebuild && Sys.file_exists (stamp_path cache) then Sys.remove (stamp_path cache);
  let given s = if s = "" then None else Some s in
  let type_error =
    match given q.type_sig with
    | None -> None
    | Some t -> (match Search.parse_type_query t with Error m -> Some m | Ok _ -> None) in
  match type_error with
  | Some m when q.callers = "" -> Error m
  | _ ->
    let idx = load_or_build ~dirs ~cache in
    let plain = q.plain || not (Unix.isatty Unix.stdout) in
    if q.callers <> "" then begin
      let refs = take q.limit (Search.search_callers idx q.callers) in
      if q.as_json then print_json (List.map Search.ref_entry_to_json refs)
      else if plain then Search.format_references_plain refs
      else Search.format_references_colored refs
    end
    else if given q.name = None && given q.type_sig = None && given q.doc = None && given q.law = None then begin
      if q.as_json then print_json []
      else Printf.printf "index contains %d entries (stdlib + deps)\n%!" (List.length idx.Search.entries)
    end
    else begin
      let results =
        take q.limit
          (Search.search_combined idx ?name:(given q.name) ?type_sig:(given q.type_sig) ?doc_query:(given q.doc)
             ?law_query:(given q.law) ()) in
      if q.as_json then print_json (List.map (fun (e, _) -> Search.entry_to_json e) results)
      else if plain then Search.format_results_plain results
      else Search.format_results_colored results
    end;
    Ok ()

(* ── `march search` ───────────────────────────────────────────────────── *)

let usage =
  "usage: march search --cache FILE [--dir DIR]... [--name TEXT] [--type TYPE] [--doc WORDS] [--law TEXT] \
   [--callers NAME] [--limit N] [--json] [--plain] [--rebuild]"

(** `march search ARGS`: its exit status. `--probe` says that the command is
    there, for a forge that has to know before anything is printed. *)
let main (args : string list) : int =
  let q = { name = ""; type_sig = ""; doc = ""; law = ""; callers = ""; limit = 20; as_json = false; plain = false } in
  let rec go q dirs cache rebuild = function
    | [] -> if cache = "" then None else Some (q, List.rev dirs, cache, rebuild)
    | "--cache" :: c :: tl -> go q dirs c rebuild tl
    | "--dir" :: d :: tl -> go q (d :: dirs) cache rebuild tl
    | "--name" :: v :: tl -> go { q with name = v } dirs cache rebuild tl
    | "--type" :: v :: tl -> go { q with type_sig = v } dirs cache rebuild tl
    | "--doc" :: v :: tl -> go { q with doc = v } dirs cache rebuild tl
    | "--law" :: v :: tl -> go { q with law = v } dirs cache rebuild tl
    | "--callers" :: v :: tl -> go { q with callers = v } dirs cache rebuild tl
    | "--limit" :: n :: tl ->
      (match int_of_string_opt n with Some limit -> go { q with limit } dirs cache rebuild tl | None -> None)
    | "--json" :: tl -> go { q with as_json = true } dirs cache rebuild tl
    | "--plain" :: tl -> go { q with plain = true } dirs cache rebuild tl
    | "--rebuild" :: tl -> go q dirs cache true tl
    | _ -> None
  in
  if args = [ "--probe" ] then (print_endline "march-search 1"; 0)
  else
    match go q [] "" false args with
    | None -> prerr_endline usage; 2
    | Some (q, dirs, cache, rebuild) ->
      match run ~dirs ~cache ~rebuild q with
      | Ok () -> 0
      | Error m -> Printf.eprintf "error: %s\n%!" m; 1
