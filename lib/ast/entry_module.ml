(** The entry module's name, for the passes that resolve a reference by name.

    The entry module's members are top-level declarations: the capability
    rows, the contract table and TIR all know its [fn f] as [f].  The entry
    file writes [Entry.f] where the bare name means something else
    ([Desugar.strip_entry_self_qual]), and so may another file when the entry
    is a test file; in any other program that is refused
    ([Typecheck_entry]).  A pass
    whose table has no [Entry.f] looks up [member "Entry.f"] = [Some "f"].

    Without that step the reference resolves to nothing, and a check that
    follows references passes over the call without a word. *)

let name : string ref = ref ""

(** [member "Entry.f"] is [Some "f"] when [Entry] is the entry module. *)
let member (r : string) : string option =
  let prefix = !name ^ "." in
  if !name <> "" && String.starts_with ~prefix r
  then
    let n = String.length prefix in
    Some (String.sub r n (String.length r - n))
  else None
