(** The store of dependency typecheck layers, [~/.march/cas/tclayers-v1/]
    (specs/features/typecheck-layer.md).  One file per key:

    {v
    <key>.layer      the Marshal'd state of the dependency modules' check
    <key>.refused    one line: why no layer can be built for this key
    <slot>.slot      the key the last build of one command asked for
    v}

    The key is the caller's ([bin/stage_typecheck.ml] and
    [Typecheck.layer_key]); this module only keeps bytes under it.  A layer is
    written to a temporary file and renamed, so a reader sees a whole file or
    none, and two builds that store the same key at once both succeed.  The
    store trims itself, least recently used first, to
    [MARCH_TYPECHECK_LAYER_MAX_MB] megabytes (default 1024) after a store.
    [forge clean --cas] removes it. *)

let version = "tclayers-v1"

(** The store's directory, or [None] when HOME is unset (no store: every
    check is whole-program). *)
let root () : string option =
  match Sys.getenv_opt "HOME" with
  | Some h when h <> "" ->
    Some (Filename.concat (Filename.concat (Filename.concat h ".march") "cas") version)
  | _ -> None

let mkdir_p = Runtime_archive.mkdir_p

(** The store's directory, made if need be, when layers can be kept there. *)
let usable () : bool =
  match root () with
  | None -> false
  | Some root ->
    (try mkdir_p root; Unix.access root [ Unix.W_OK; Unix.R_OK ]; true
     with Unix.Unix_error _ | Sys_error _ -> false)

let layer_path root key = Filename.concat root (key ^ ".layer")
let slot_path root slot = Filename.concat root (slot ^ ".slot")
let refused_path root key = Filename.concat root (key ^ ".refused")

let read_all path : string option =
  match In_channel.with_open_bin path In_channel.input_all with
  | s -> Some s
  | exception Sys_error _ -> None

(* A layer file is exactly one Marshal value.  A file of another length is
   not one this compiler wrote whole. *)
let well_formed (s : string) : bool =
  String.length s >= Marshal.header_size
  && (match Marshal.total_size (Bytes.unsafe_of_string s) 0 with
      | n -> n = String.length s
      | exception _ -> false)

type lookup = Hit of string | Refused of string | Miss

let lookup ~(key : string) : lookup =
  match root () with
  | None -> Miss
  | Some root ->
    let p = layer_path root key in
    (match read_all p with
     | Some s when well_formed s ->
       (* Mark it used, for the trim. *)
       (try Unix.utimes p 0.0 0.0 with Unix.Unix_error _ -> ());
       Hit s
     | Some _ -> (try Sys.remove p with Sys_error _ -> ()); Miss
     | None ->
       (match read_all (refused_path root key) with
        | Some why -> Refused (String.trim why)
        | None -> Miss))

let write_atomic path (contents : string) : unit =
  let tmp = Printf.sprintf "%s.%d.tmp" path (Unix.getpid ()) in
  (try
     Out_channel.with_open_bin tmp (fun oc -> Out_channel.output_string oc contents);
     Sys.rename tmp path
   with e -> (try Sys.remove tmp with Sys_error _ -> ()); raise e)

let max_bytes () : int =
  let mb = match Option.bind (Sys.getenv_opt "MARCH_TYPECHECK_LAYER_MAX_MB") int_of_string_opt with
    | Some n when n >= 0 -> n
    | _ -> 1024 in
  mb * 1024 * 1024

(** Remove the least recently used layers until the store is under its
    limit, and any temporary file a dead process left (older than an hour). *)
let trim () : unit =
  match root () with
  | None -> ()
  | Some root ->
    (match Sys.readdir root with
     | exception Sys_error _ -> ()
     | names ->
       let now = Unix.gettimeofday () in
       let entries =
         Array.to_list names
         |> List.filter_map (fun n ->
             let p = Filename.concat root n in
             match Unix.stat p with
             | exception Unix.Unix_error _ -> None
             | st ->
               if Filename.check_suffix n ".tmp" then begin
                 if now -. st.Unix.st_mtime > 3600.0 then (try Sys.remove p with Sys_error _ -> ());
                 None
               end else Some (p, st.Unix.st_size, st.Unix.st_mtime)) in
       let total = List.fold_left (fun acc (_, sz, _) -> acc + sz) 0 entries in
       let limit = max_bytes () in
       if total > limit then begin
         let oldest_first = List.sort (fun (_, _, a) (_, _, b) -> compare a b) entries in
         ignore (List.fold_left (fun total (p, sz, _) ->
             if total > limit then ((try Sys.remove p with Sys_error _ -> ()); total - sz)
             else total) total oldest_first)
       end)

let store ~(key : string) (blob : string) : unit =
  match root () with
  | None -> ()
  | Some root ->
    (try
       mkdir_p root;
       write_atomic (layer_path root key) blob;
       trim ()
     with Unix.Unix_error _ | Sys_error _ -> ())

let refuse ~(key : string) (why : string) : unit =
  match root () with
  | None -> ()
  | Some root ->
    (try
       mkdir_p root;
       write_atomic (refused_path root key) (why ^ "\n")
     with Unix.Unix_error _ | Sys_error _ -> ())

(** The key the last build of [slot] (one command in one directory) asked
    for.  A build that finds no layer makes one only when the build before it
    asked for the same key: a project whose dependency sources change on
    every build then never pays for a layer it cannot use again. *)
let last_key ~(slot : string) : string option =
  match root () with
  | None -> None
  | Some root -> Option.map String.trim (read_all (slot_path root slot))

let set_last_key ~(slot : string) (key : string) : unit =
  match root () with
  | None -> ()
  | Some root ->
    (try
       mkdir_p root;
       write_atomic (slot_path root slot) (key ^ "\n")
     with Unix.Unix_error _ | Sys_error _ -> ())
