(** `forge impact NAME`: what another version of a dependency would change for
    this project, before it is installed.

    The command runs in the March program (forge/march/cmd_impact.march, and
    the rules in forge/march/impact.march).  It has no OCaml version: the
    comparison never had one. *)

(** `forge impact`.  Returns the exit code: 1 when the project would stop
    compiling. *)
let run ?(all = false) ?path ?wanted ~(name : string) () : (int, string) result =
  let option flag = function Some v -> [ flag; v ] | None -> [] in
  match
    March_program.run_checked (March_program.Unchecked { quiet = false })
      ([ "impact" ] @ (if all then [ "--all" ] else []) @ option "--to" wanted @ option "--path" path @ [ "--"; name ])
  with
  | Some status -> Ok status
  | None ->
    Error
      "`forge impact` runs in the forge-march program, which was not found next to forge (or FORGE_MARCH_BIN \
       is `off`). Set FORGE_MARCH_BIN to its path."
