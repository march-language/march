(** What one unit's emission read from tables keyed by a name, recorded so
    that a later build can tell whether emitting the unit again would read
    the same (the pre-emit key of the object store:
    specs/progress/2026-12-26-emit-skip.md, lib/cas/unit_key.ml).

    A table read through {!note} is a TRACED input of a unit's IR text: it is
    not hashed whole into the unit's key.  Instead each lookup made while a
    {!recorder} is installed is kept as (table, key, digest of the answer),
    and {!holds} asks the same questions of the present tables.  A unit whose
    key and trace both match would be emitted to the same text.

    This is for tables that change with every edit although one unit reads
    few of their entries (source positions).  A table that is NOT traced must
    be in the whole-program digest ({!March_cas.Unit_key.program_digest});
    there is no third kind.

    No dependency on the rest of the library: {!Provenance} calls into it. *)

(** One lookup: the table, the key asked for, a digest of the answer. *)
type read = string * string * string

type recorder = (string * string, string) Hashtbl.t

(* The digest of an answer.  The driver installs BLAKE3; the default is the
   standard library's, for programs that link this library alone. *)
let hash : (string -> string) ref = ref (fun s -> Digest.to_hex (Digest.string s))

let digest (v : 'a) : string = !hash (Marshal.to_string v [ Marshal.No_sharing ])

let current : recorder option ref = ref None

(* table -> the present answer's digest for a key. *)
let probes : (string, string -> string) Hashtbl.t = Hashtbl.create 8

(** Declare a traced table: [probe key] is the digest {!note} would record
    for a lookup of [key] now. *)
let register (table : string) (probe : string -> string) : unit =
  Hashtbl.replace probes table probe

let recording () = !current <> None

(** Record that [table] answered [v] for [key].  Nothing when no recorder is
    installed, so a lookup outside emission costs one test. *)
let note (table : string) (key : string) (v : 'a) : unit =
  match !current with
  | None -> ()
  | Some r ->
    if not (Hashtbl.mem r (table, key)) then Hashtbl.replace r (table, key) (digest v)

let create () : recorder = Hashtbl.create 256

(** Run [f] with [r] installed; lookups add to it.  Nested calls restore the
    outer recorder. *)
let with_recorder (r : recorder) (f : unit -> 'a) : 'a =
  let saved = !current in
  current := Some r;
  Fun.protect ~finally:(fun () -> current := saved) f

(** The recorded lookups, in a fixed order. *)
let reads (r : recorder) : read list =
  Hashtbl.fold (fun (t, k) d acc -> (t, k, d) :: acc) r [] |> List.sort compare

(** Every recorded lookup has the same answer now.  A table nobody
    registered answers nothing, so its reads never hold. *)
let holds (reads : read list) : bool =
  List.for_all (fun (t, k, d) ->
      match Hashtbl.find_opt probes t with
      | Some probe -> String.equal (probe k) d
      | None -> false)
    reads
