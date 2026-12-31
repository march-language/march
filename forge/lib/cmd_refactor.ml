(** forge refactor — project-wide, parser-based refactorings.

    Thin wrapper over [March_refactor.Refactor]: resolves the project root and
    renders the engine's per-file outcome. The actual transforms live in
    lib/refactor. *)

module Refactor = March_refactor.Refactor
module Refactor_cli = March_refactor.Refactor_cli

let with_root f =
  match Project.load () with
  | Error msg -> Error msg
  | Ok proj -> f proj.Project.root

let print_outcome ~dry_run (o : Refactor.outcome) =
  List.iter (fun (c : Refactor.file_change) ->
      Printf.printf "%s %s (%d edit%s)\n"
        (if dry_run then "would change" else "changed")
        c.Refactor.fc_path c.Refactor.fc_count
        (if c.Refactor.fc_count = 1 then "" else "s"))
    o.Refactor.changes;
  List.iter (fun (p, r) -> Printf.printf "skipped %s: %s\n" p r) o.Refactor.skipped;
  let n = List.length o.Refactor.changes in
  if n = 0 && o.Refactor.skipped = [] then Printf.printf "no matches found\n%!"
  else Printf.printf "%d file%s %s%s\n%!"
      n (if n = 1 then "" else "s")
      (if dry_run then "would be changed" else "changed")
      (if dry_run then " (dry run — nothing written)" else "")

(* The March program does it when there is one (forge/march/cmd_refactor.march);
   it ends with 3, having changed nothing, when the project's toolchain has no
   `march refactor`. *)
let go ~dry_run args request =
  match March_program.run ([ "refactor" ] @ (if dry_run then [ "--dry-run" ] else []) @ args) with
  | Some 0 -> Ok ()
  | None | Some 3 ->
    with_root (fun root ->
        Result.map (print_outcome ~dry_run) (Refactor_cli.run ~root ~dry_run (request root)))
  | Some status -> exit status

let rename ~old_name ~new_name ~kind ~pattern ~dry_run () =
  go ~dry_run
    ([ "rename"; old_name; new_name; "--kind"; kind ] @ if pattern then [ "--pattern" ] else [])
    (fun _ -> Refactor_cli.Rename { old_name; new_name; kind; pattern })

let fix ~dry_run () = go ~dry_run [ "fix" ] (fun _ -> Refactor_cli.Fix)

let move ~decl ~dest ~dry_run () =
  go ~dry_run [ "move"; decl; dest ]
    (fun root ->
       Refactor_cli.Move { decl; dest = (if Filename.is_relative dest then Filename.concat root dest else dest) })

let replace ~pat ~tmpl ~dry_run () =
  go ~dry_run [ "replace"; pat; tmpl ] (fun _ -> Refactor_cli.Replace { pat; tmpl })

let bundle ~fn_name ~record ~dry_run () =
  go ~dry_run
    ([ "bundle"; fn_name ] @ if record = "" then [] else [ "--record"; record ])
    (fun _ -> Refactor_cli.Bundle { fn_name; record = (if record = "" then None else Some record) })
