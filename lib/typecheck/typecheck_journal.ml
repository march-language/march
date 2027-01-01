(** A record of what the check of one module group writes to the typechecker's
    shared tables (specs/features/typecheck-module-store.md).

    A module's result can be used again only if everything its check did can be
    done again without running it.  Most of what a check does is to write to
    tables that outlive it: the type of every expression, each function's
    capabilities, and so on.  While {!recording} is set, every write to a
    {!watched} table is noted here, in order, and {!replay} does the same
    writes later.

    The writes are caught by a module [Hashtbl] that stands in front of the
    standard one: a typechecker file that writes to a watched table opens this
    module.  A write that is done twice with the same value is still noted,
    which comparing a table before and after would miss: if another module
    wrote that entry first, both writes count. *)

type op =
  | Replace of Obj.t * Obj.t
  | Add of Obj.t * Obj.t
  | Remove of Obj.t

let recording : bool ref = ref false

(** The tables whose writes are noted, by position. *)
let watched : (Obj.t, Obj.t) Stdlib.Hashtbl.t array ref = ref [||]

(** Per table: its entries are added to, not replaced ([fn_refs] of an actor's
    bare name collects every module's actors of that name), so a write can be
    done again only onto an entry that is not there yet. *)
let merging : bool array ref = ref [||]

(** Newest first: the table's position and the write. *)
let log : (int * op) list ref = ref []

(** Why what was recorded cannot be replayed, if it cannot. *)
let broken : string option ref = ref None

let break why = if !recording && !broken = None then broken := Some why

(** Display names of records registered while recording, newest first
    ([Typecheck_types.register_record_name]): what a registration does depends
    on the ones before it, so the call is repeated, not its effect. *)
let record_names : (string * Obj.t) list ref = ref []

(** A record's display name was looked up, so a message may hold it. *)
let displayed : bool ref = ref false

let position (t : ('a, 'b) Stdlib.Hashtbl.t) : int =
  let t : (Obj.t, Obj.t) Stdlib.Hashtbl.t = Obj.magic t in
  let ws = !watched in
  let rec go i = if i = Array.length ws then -1 else if ws.(i) == t then i else go (i + 1) in
  go 0

(* The keys of merging tables written so far. *)
let merged : (int * Obj.t, unit) Stdlib.Hashtbl.t = Stdlib.Hashtbl.create 64

let note t op =
  let i = position t in
  if i >= 0 then begin
    (if !merging.(i) then
       match op with
       | Replace (k, _) | Add (k, _) | Remove k ->
         if not (Stdlib.Hashtbl.mem merged (i, k)) then begin
           if Stdlib.Hashtbl.mem (Obj.magic t) k then
             break "it adds to an entry that another module made";
           Stdlib.Hashtbl.replace merged (i, k) ()
         end);
    log := (i, op) :: !log
  end

module Hashtbl = struct
  include Stdlib.Hashtbl

  let replace t k v =
    if !recording then note t (Replace (Obj.repr k, Obj.repr v));
    Stdlib.Hashtbl.replace t k v

  let add t k v =
    if !recording then note t (Add (Obj.repr k, Obj.repr v));
    Stdlib.Hashtbl.add t k v

  let remove t k =
    if !recording then note t (Remove (Obj.repr k));
    Stdlib.Hashtbl.remove t k

  let whole what t =
    if !recording && position t >= 0 then break ("a shared table was " ^ what)

  let reset t = whole "reset" t; Stdlib.Hashtbl.reset t
  let clear t = whole "cleared" t; Stdlib.Hashtbl.clear t
  let filter_map_inplace f t = whole "filtered" t; Stdlib.Hashtbl.filter_map_inplace f t
end

(** Run [f] and return its result with the writes it made, oldest first, one
    array per table position, or why they cannot be replayed. *)
let record ~(tables : (Obj.t, Obj.t) Stdlib.Hashtbl.t array) ~merging:(m : bool array) (f : unit -> 'a)
    : 'a * ((int * op array) list, string) result =
  if !recording then invalid_arg "Typecheck_journal.record: nested";
  watched := tables; merging := m; Stdlib.Hashtbl.reset merged; log := []; broken := None; record_names := []; displayed := false;
  recording := true;
  let r = Fun.protect ~finally:(fun () -> recording := false; watched := [||]) f in
  let entries = !log in
  log := [];
  match !broken with
  | Some why -> (r, Error why)
  | None ->
    let by = Array.make (Array.length tables) [] in
    List.iter (fun (i, op) -> by.(i) <- op :: by.(i)) entries;
    (r, Ok (List.filter_map (fun i ->
         match by.(i) with [] -> None | ops -> Some (i, Array.of_list ops))
         (List.init (Array.length tables) Fun.id)))

let replay (t : (Obj.t, Obj.t) Stdlib.Hashtbl.t) (ops : op array) : unit =
  Array.iter (function
      | Replace (k, v) -> Stdlib.Hashtbl.replace t k v
      | Add (k, v) -> Stdlib.Hashtbl.add t k v
      | Remove k -> Stdlib.Hashtbl.remove t k) ops
