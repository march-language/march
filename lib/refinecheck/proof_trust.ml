(** Trust boundaries that can be withheld in a diagnostic proof recheck. *)
module A = March_ast.Ast
module Ids = Set.Make (String)

type kind = Assumed_return | Cached_lemma

type t = { id : string; name : string; span : A.span; kind : kind }

let kind_name = function Assumed_return -> "assumed-return" | Cached_lemma -> "stdlib-manifest"

let allowlist : Ids.t option ref = ref None
let probing () = Option.is_some !allowlist
let set_allowlist ids = allowlist := Some (Ids.of_list ids)

let catalog : (string, t) Hashtbl.t = Hashtbl.create 32
let reset () = Hashtbl.clear catalog
let all () = Hashtbl.fold (fun _ entry entries -> entry :: entries) catalog []
  |> List.sort (fun a b -> compare (a.name, a.id) (b.name, b.id))

let allow kind name (span : A.span) =
  if not !March_refine.Solver.proof_diagnostics && not (probing ()) then true
  else
    let id = Digest.to_hex (Digest.string (Printf.sprintf "%s\000%s\000%s\000%d\000%d"
      (kind_name kind) name span.file span.start_line span.start_col)) in
    match !allowlist with
    | Some ids -> Ids.mem id ids
    | None -> Hashtbl.replace catalog id { id; name; span; kind }; true
