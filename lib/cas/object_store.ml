(** Content-addressed store of compiled unit objects.

    Package B5 of specs/plans/2026-12-21-compiler-speed-parallel-plan.md.  A
    dev build that is split into several LLVM units (MARCH_UNITS,
    [lib/tir/llvm_units.ml]) compiles each unit with its own [clang -c].
    After an edit most units have the IR text they had before, so their
    objects can be reused.  This module keeps those objects, keyed on what
    decides their bytes.

    The key
    ───────
    [key ~ir ~fields] is BLAKE3 over the unit's exact IR text and a list of
    named fields the driver supplies ([Stage_backend.object_key_fields]): the
    march executable's identity, the C compiler (its command, its
    [--version] text and the file it resolves to), the target, the build
    mode, the complete flag string of the unit compile command, the file
    name clang is given (clang records it in the object), and the
    environment variables clang reads.  Every field is length-prefixed, so
    two field lists never hash the same bytes.  A field that might matter
    goes in: a field too many costs a compile, a field too few links a
    stale object into someone's binary.

    Layout, under [~/.march/cas/objects-v1/]
    ────────────────────────────────────────
      <2 hex>/<62 hex>.o      the object, read-only
      <2 hex>/<62 hex>.sum    BLAKE3 of the object's bytes
      tmp/<pid>.<n>.<key>/    a build in progress ([slot])
      pre/<2 hex>/<62 hex>.rec  a record: what a build that emitted a unit
                              keeps under the unit's pre-emit key
                              ([Unit_key]), so the next build can leave the
                              unit out of emission ([put_record])

    Writing
    ───────
    A unit is compiled into a private [slot] directory.  [commit] then gives
    the build its own name for the object first (see pinning), writes the
    checksum, and renames the object into place.  [Unix.rename] is atomic:
    a reader sees the whole object or none.  Two processes building the same
    key write the same bytes (clang is deterministic for one input name and
    one flag string; [MARCH_OBJECT_STORE_VERIFY] checks that), so whichever
    rename lands last leaves a valid entry.

    Pinning
    ───────
    The linker must not read the store: a trim running in another process
    could delete an entry between the lookup and the link.  [find] and
    [commit] therefore hand the build a path of its own, [dest], in the
    build's directory: a hard link to the stored object, or, when the store
    is on another filesystem, a copy read from one open descriptor.  Either
    way the bytes stay readable after the store's name for them is gone.  A
    lookup that loses to a trim is a miss and the unit is built.  The build
    removes [dest] when it is done (the driver does, on every exit path).

    Reading
    ───────
    [find] checks the pinned bytes against the entry's checksum.  An entry
    whose checksum is missing or wrong is removed and reported as a miss, so
    a truncated or damaged object is rebuilt, never linked.

    Size
    ────
    [trim] deletes the least recently used entries (a hit touches its entry)
    once the store passes [max_bytes], down to four fifths of it, and removes
    build directories a dead process left.  The driver runs it after a build
    that stored something.  [forge clean --cas] removes the whole store. *)

let version = "objects-v1"

(** The store's directory, or [None] when HOME is unset (no store: the
    build compiles every unit, as it did before this module). *)
let root () : string option =
  match Sys.getenv_opt "HOME" with
  | Some h when h <> "" ->
    Some (Filename.concat (Filename.concat (Filename.concat h ".march") "cas") version)
  | _ -> None

type t = { root : string }

let mkdir_p = Runtime_archive.mkdir_p

(** Open (and create) the store.  [None] when it cannot be used. *)
let open_store ?root:(r = root ()) () : t option =
  match r with
  | None -> None
  | Some root ->
    (try
       mkdir_p (Filename.concat root "tmp");
       Some { root }
     with Unix.Unix_error _ | Sys_error _ -> None)

let add_field (b : Buffer.t) (s : string) : unit =
  Buffer.add_string b (string_of_int (String.length s));
  Buffer.add_char b ':';
  Buffer.add_string b s

(** A name for an IR text that stands for the text in {!key}: its length and
    its BLAKE3.  A build that does not emit a unit knows the unit's text by
    this name alone ({!put_record}). *)
type ir_name = { ir_len : int; ir_hash : string }

let ir_name (ir : string) : ir_name =
  { ir_len = String.length ir; ir_hash = Blake3.hash (Bytes.unsafe_of_string ir) }

let string_of_ir_name (n : ir_name) : string = Printf.sprintf "%d:%s" n.ir_len n.ir_hash

let ir_name_of_string (s : string) : ir_name option =
  match String.index_opt s ':' with
  | Some i ->
    (match int_of_string_opt (String.sub s 0 i) with
     | Some ir_len when ir_len >= 0 ->
       Some { ir_len; ir_hash = String.sub s (i + 1) (String.length s - i - 1) }
     | _ -> None)
  | None -> None

(** The key of a unit: its exact IR text, by name, and every named field. *)
let key_of_name ~(ir : ir_name) ~(fields : (string * string) list) : string =
  let b = Buffer.create 1024 in
  add_field b "march-object-store";
  add_field b version;
  add_field b (string_of_int ir.ir_len);
  add_field b ir.ir_hash;
  List.iter (fun (name, value) -> add_field b name; add_field b value) fields;
  Blake3.hash_string (Buffer.contents b)

let key ~(ir : string) ~(fields : (string * string) list) : string =
  key_of_name ~ir:(ir_name ir) ~fields

let entry_path (t : t) (key : string) : string =
  Filename.concat (Filename.concat t.root (String.sub key 0 2))
    (String.sub key 2 (String.length key - 2) ^ ".o")

let sum_path (t : t) (key : string) : string =
  Filename.remove_extension (entry_path t key) ^ ".sum"

let read_file = Runtime_archive.read_file

let digest_file (path : string) : string option =
  Option.map (fun s -> Blake3.hash (Bytes.unsafe_of_string s)) (read_file path)

let remove_quiet (path : string) : unit =
  try Sys.remove path with Sys_error _ -> ()

(* Copy everything [fd] still has to [dest], through a temporary beside
   [dest]. *)
let copy_from_fd (fd : Unix.file_descr) ~(dest : string) : unit =
  let tmp = Printf.sprintf "%s.pin.%d" dest (Unix.getpid ()) in
  let out = Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC; Unix.O_CLOEXEC ] 0o644 in
  (try
     let buf = Bytes.create 65536 in
     let rec loop () =
       let n = Unix.read fd buf 0 (Bytes.length buf) in
       if n > 0 then begin
         let rec write off =
           if off < n then write (off + Unix.write out buf off (n - off)) in
         write 0;
         loop ()
       end in
     loop ();
     Unix.close out
   with e -> (try Unix.close out with Unix.Unix_error _ -> ()); remove_quiet tmp; raise e);
  Sys.rename tmp dest

(** Give the build its own name [dest] for the bytes of [src]: a hard link,
    or a copy read from one open descriptor when a link cannot be made
    (another filesystem).  [`Gone] when [src] is not there any more.
    [force_copy] is for tests of the copy path. *)
let pin ?(force_copy = false) ~(src : string) ~(dest : string) () : [ `Pinned | `Gone ] =
  remove_quiet dest;
  let copy () =
    match Unix.openfile src [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 with
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> `Gone
    | fd ->
      Fun.protect ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ())
        (fun () -> copy_from_fd fd ~dest);
      `Pinned in
  if force_copy then copy ()
  else
    match Unix.link src dest with
    | () -> `Pinned
    | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
      (* [src] is gone, or [dest]'s directory is: tell them apart. *)
      if Sys.file_exists src then copy () else `Gone
    | exception Unix.Unix_error _ -> copy ()

let touch (path : string) : unit =
  try Unix.utimes path 0.0 0.0 with Unix.Unix_error _ -> ()

(** Look [key] up and pin it at [dest].  [true]: [dest] holds the stored
    object, checked against its checksum.  [false]: no usable entry (none,
    one a trim removed first, or one whose checksum is missing or wrong,
    which is removed); [dest] does not exist. *)
let find ?force_copy (t : t) ~(key : string) ~(dest : string) : bool =
  let entry = entry_path t key in
  match pin ?force_copy ~src:entry ~dest () with
  | exception (Unix.Unix_error _ | Sys_error _) -> remove_quiet dest; false
  | `Gone -> false
  | `Pinned ->
    let recorded = Option.map String.trim (read_file (sum_path t key)) in
    (match recorded, digest_file dest with
     | Some want, Some got when want = got ->
       touch entry;
       true
     | _ ->
       (* Damaged, or half an entry: drop it so the unit is built again. *)
       remove_quiet dest;
       remove_quiet entry;
       remove_quiet (sum_path t key);
       false)

(* ── Records: what a build knows about a unit before emitting it ──────── *)

(* A record is a small file under [pre/], named by the unit's pre-emit key
   ([Unit_key]): the BLAKE3 of the payload, a newline, the payload.  The
   payload is the driver's: the unit's {!ir_name} and what the emitter kept
   ([March_tir.Llvm_units.kept]).  A record says "a unit with this key was
   emitted to the text of this name"; the object itself is looked up under
   {!key_of_name} as always, so a record whose object is gone costs one
   emission and nothing else. *)
let record_path (t : t) (key : string) : string =
  Filename.concat (Filename.concat (Filename.concat t.root "pre") (String.sub key 0 2))
    (String.sub key 2 (String.length key - 2) ^ ".rec")

(** The payload stored under [key], or [None]: no record, or one that does
    not match its checksum (removed). *)
let get_record (t : t) ~(key : string) : string option =
  let path = record_path t key in
  match read_file path with
  | None -> None
  | Some s ->
    (match String.index_opt s '\n' with
     | Some i
       when String.sub s 0 i
            = Blake3.hash_string (String.sub s (i + 1) (String.length s - i - 1)) ->
       touch path;
       Some (String.sub s (i + 1) (String.length s - i - 1))
     | _ -> remove_quiet path; None)

(** Store [payload] under [key], replacing what was there.  Written beside
    the record and renamed into place; a failure stores nothing. *)
let put_record (t : t) ~(key : string) (payload : string) : unit =
  let path = record_path t key in
  try
    mkdir_p (Filename.dirname path);
    let tmp = Printf.sprintf "%s.%d.tmp" path (Unix.getpid ()) in
    let oc = open_out_bin tmp in
    (try
       output_string oc (Blake3.hash_string payload);
       output_char oc '\n';
       output_string oc payload;
       close_out oc
     with e -> close_out_noerr oc; remove_quiet tmp; raise e);
    Sys.rename tmp path
  with Sys_error _ | Unix.Unix_error _ -> ()

(** A build in progress: the unit's IR goes to [ll] (the name is the same
    for every unit, because clang writes it into the object) and clang's
    output to [obj].  Private to this process. *)
type slot = { slot_key : string; dir : string; ll : string; obj : string }

let slot_counter = ref 0

let input_name = "march_unit.ll"

(* [label] names the unit in the directory's name (`u3`), for a person
   reading a clang command line. *)
let slot ?(label = "u") (t : t) ~(key : string) : slot =
  incr slot_counter;
  let dir = Filename.concat (Filename.concat t.root "tmp")
      (Printf.sprintf "%d.%d.%s.%s" (Unix.getpid ()) !slot_counter label (String.sub key 0 16)) in
  mkdir_p dir;
  { slot_key = key; dir;
    ll = Filename.concat dir input_name;
    obj = Filename.concat dir "march_unit.o" }

(** Remove a slot and what is left in it. *)
let discard (s : slot) : unit =
  (match Sys.readdir s.dir with
   | names -> Array.iter (fun n -> remove_quiet (Filename.concat s.dir n)) names
   | exception Sys_error _ -> ());
  (try Unix.rmdir s.dir with Unix.Unix_error _ -> ())

let write_atomic ~(tmp : string) ~(path : string) (data : string) : unit =
  let oc = open_out_bin tmp in
  (try output_string oc data; close_out oc
   with e -> close_out_noerr oc; raise e);
  Sys.rename tmp path

(** Publish the object clang wrote to [s.obj] and pin it at [dest].  The
    pin comes first, from the slot's own file, so no trim can take the
    object away from this build.  A failure to publish is not an error: the
    build has its object and the entry is just not stored.  [Error] only
    when [dest] could not be given the object. *)
let commit ?force_copy (t : t) (s : slot) ~(dest : string) : (unit, string) result =
  let finish r = discard s; r in
  if not (Sys.file_exists s.obj) then finish (Error "the compile wrote no object")
  else begin
    (try Unix.chmod s.obj 0o444 with Unix.Unix_error _ -> ());
    match pin ?force_copy ~src:s.obj ~dest () with
    | exception (Unix.Unix_error (e, _, _)) ->
      finish (Error (Printf.sprintf "cannot place %s: %s" dest (Unix.error_message e)))
    | exception Sys_error m -> finish (Error m)
    | `Gone -> finish (Error "the compiled object disappeared")
    | `Pinned ->
      (try
         match digest_file s.obj with
         | None -> ()
         | Some sum ->
           let entry = entry_path t s.slot_key in
           mkdir_p (Filename.dirname entry);
           (* The checksum first: an object in place always has one. *)
           write_atomic ~tmp:(Filename.concat s.dir "sum") ~path:(sum_path t s.slot_key) (sum ^ "\n");
           Sys.rename s.obj entry
       with Unix.Unix_error _ | Sys_error _ -> ());
      finish (Ok ())
  end

type outcome = Hit | Built

(** Pin the object for [key] at [dest], building it when the store has
    none: [build ~ll ~obj] must compile the unit, whose IR it writes or
    links at [ll], into [obj], and return whether it succeeded.  [dest]
    stays valid until the caller removes it, whatever happens to the store
    meanwhile.  [on_entry_seen] runs after the entry was seen to exist and
    before it is pinned; tests use it to evict the entry in that window, and
    the lookup then misses and the unit is built (the retry). *)
let find_or_build ?force_copy ?(on_entry_seen = fun () -> ()) (t : t) ~(key : string)
    ~(dest : string) ~(build : ll:string -> obj:string -> bool) : (outcome, string) result =
  let hit =
    Sys.file_exists (entry_path t key)
    && (on_entry_seen (); find ?force_copy t ~key ~dest) in
  if hit then Ok Hit
  else begin
    let s = slot t ~key in
    match build ~ll:s.ll ~obj:s.obj with
    | exception e -> discard s; raise e
    | false -> discard s; Error "the unit failed to compile"
    | true -> Result.map (fun () -> Built) (commit ?force_copy t s ~dest)
  end

let same_bytes (a : string) (b : string) : bool =
  match read_file a, read_file b with
  | Some x, Some y -> String.equal x y
  | _ -> false

(* ── Size ─────────────────────────────────────────────────────────────── *)

let default_max_bytes = 2 * 1024 * 1024 * 1024

(** The size limit: MARCH_OBJECT_STORE_MAX_MB megabytes, 2048 by default.
    0 means no automatic trim. *)
let max_bytes () : int =
  match Option.bind (Sys.getenv_opt "MARCH_OBJECT_STORE_MAX_MB") int_of_string_opt with
  | Some mb when mb >= 0 -> mb * 1024 * 1024
  | _ -> default_max_bytes

let is_shard (name : string) : bool =
  String.length name = 2
  && String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) name

(* Every stored object, and every record ({!put_record}): (path, size, last
   use). *)
let entries (t : t) : (string * int * float) list =
  let scan root suffix acc =
    let shards = try Sys.readdir root with Sys_error _ -> [||] in
    Array.fold_left (fun acc shard ->
        if not (is_shard shard) then acc
        else
          let dir = Filename.concat root shard in
          let names = try Sys.readdir dir with Sys_error _ -> [||] in
          Array.fold_left (fun acc n ->
              if not (Filename.check_suffix n suffix) then acc
              else
                let p = Filename.concat dir n in
                match Unix.stat p with
                | st -> (p, st.Unix.st_size, st.Unix.st_mtime) :: acc
                | exception Unix.Unix_error _ -> acc)
            acc names)
      acc shards in
  scan t.root ".o" [] |> scan (Filename.concat t.root "pre") ".rec"

(** Number of objects and their total size (records not counted). *)
let stats (t : t) : int * int =
  List.fold_left (fun (n, b) (p, size, _) ->
      if Filename.check_suffix p ".o" then (n + 1, b + size) else (n, b)) (0, 0) (entries t)

let pid_alive (pid : int) : bool =
  match Unix.kill pid 0 with
  | () -> true
  | exception Unix.Unix_error (Unix.ESRCH, _, _) -> false
  | exception Unix.Unix_error _ -> true

(* Build directories whose process is gone (killed before it could clean
   up), and checksums whose object is gone. *)
let sweep_leftovers (t : t) : unit =
  let tmp = Filename.concat t.root "tmp" in
  (match Sys.readdir tmp with
   | exception Sys_error _ -> ()
   | names ->
     Array.iter (fun n ->
         let dead = match String.index_opt n '.' with
           | Some i ->
             (match int_of_string_opt (String.sub n 0 i) with
              | Some pid -> not (pid_alive pid)
              | None -> true)
           | None -> true in
         if dead then begin
           let dir = Filename.concat tmp n in
           (match Sys.readdir dir with
            | fs -> Array.iter (fun f -> remove_quiet (Filename.concat dir f)) fs
            | exception Sys_error _ -> ());
           (try Unix.rmdir dir with Unix.Unix_error _ -> ())
         end) names);
  let shards = try Sys.readdir t.root with Sys_error _ -> [||] in
  Array.iter (fun shard ->
      if is_shard shard then begin
        let dir = Filename.concat t.root shard in
        let names = try Sys.readdir dir with Sys_error _ -> [||] in
        Array.iter (fun n ->
            if Filename.check_suffix n ".sum"
            && not (Sys.file_exists (Filename.concat dir (Filename.remove_extension n ^ ".o")))
            then begin
              (* Only one a publisher is not about to complete: older than a minute. *)
              let p = Filename.concat dir n in
              match Unix.stat p with
              | st when Unix.gettimeofday () -. st.Unix.st_mtime > 60.0 -> remove_quiet p
              | _ -> ()
              | exception Unix.Unix_error _ -> ()
            end) names
      end) shards

(** Bring the store under [max_bytes] (to four fifths of it), least recently
    used first, objects and records ({!put_record}) alike.  Returns the
    number of objects removed and their bytes.
    Safe beside running builds: a build's pinned objects are its own names
    for the bytes, and a lookup that finds its entry gone builds the unit. *)
let trim ?(max_bytes = max_bytes ()) (t : t) : int * int =
  sweep_leftovers t;
  let es = entries t in
  let total = List.fold_left (fun b (_, size, _) -> b + size) 0 es in
  if total <= max_bytes then (0, 0)
  else begin
    let target = max_bytes / 5 * 4 in
    let oldest_first =
      List.sort (fun (p1, _, m1) (p2, _, m2) ->
          match compare m1 m2 with 0 -> compare p1 p2 | c -> c) es in
    let left = ref total and removed = ref 0 and freed = ref 0 in
    List.iter (fun (p, size, _) ->
        if !left > target then begin
          (* The object first, then its checksum: see [find]. *)
          remove_quiet p;
          remove_quiet (Filename.remove_extension p ^ ".sum");
          left := !left - size;
          (* The result counts objects; records go by the same rule. *)
          if Filename.check_suffix p ".o" then begin
            incr removed;
            freed := !freed + size
          end
        end) oldest_first;
    (!removed, !freed)
  end

(** Remove the whole store. *)
let clear (t : t) : unit = Runtime_archive.rm_rf t.root
