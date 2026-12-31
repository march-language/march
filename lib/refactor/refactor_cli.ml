(** `march refactor`: the engine for a program that has no parser, the forge
    written in March (forge/march/cmd_refactor.march).

    It prints `march-refactor 1`, then a line for each file, with tabs in
    between: `changed PATH EDITS` or `skipped PATH REASON`; or a single
    `error MESSAGE`. Files are written unless [--dry-run]. *)

let usage =
  "usage: march refactor (rename OLD NEW [--kind K] [--pattern] | move DECL DEST | replace PATTERN TEMPLATE | fix | \
   bundle FN [--record NAME]) --root DIR [--dry-run]"

type request =
  | Rename of { old_name : string; new_name : string; kind : string; pattern : bool }
  | Move of { decl : string; dest : string }
  | Replace of { pat : string; tmpl : string }
  | Fix
  | Bundle of { fn_name : string; record : string option }

(** Do it. A pattern that is no regular expression, or a file that cannot be
    written, is an [Error]. *)
let run ~root ~dry_run (r : request) : (Refactor.outcome, string) result =
  try
  match r with
  | Rename { old_name; new_name; kind; pattern = false } -> Ok (Refactor.rename_symbol ~root ~old_name ~new_name ~kind ~dry_run)
  | Rename { old_name; new_name; kind; pattern = true } ->
    (try Ok (Refactor.rename_pattern ~root ~regex:old_name ~replacement:new_name ~kind ~dry_run)
     with Failure m -> Error (Printf.sprintf "bad pattern %S: %s" old_name m))
  | Move { decl; dest } -> Refactor.move_decl ~root ~decl_name:decl ~dest ~dry_run
  | Replace { pat; tmpl } -> Refactor.replace_project ~root ~pat ~tmpl ~dry_run
  | Fix -> Ok (Refactor.fix_project ~root ~dry_run)
  | Bundle { fn_name; record } -> Refactor.bundle_fn ~root ~fn_name ?record_name:record ~dry_run ()
  with Sys_error m -> Error m

let text (r : (Refactor.outcome, string) result) : string =
  let one_line = String.map (function '\n' | '\r' | '\t' -> ' ' | c -> c) in
  "march-refactor 1\n"
  ^ match r with
  | Error m -> "error\t" ^ m ^ "\n"
  | Ok o ->
    String.concat ""
      (List.map (fun (c : Refactor.file_change) -> Printf.sprintf "changed\t%s\t%d\n" c.fc_path c.fc_count) o.changes
       @ List.map (fun (p, why) -> Printf.sprintf "skipped\t%s\t%s\n" p (one_line why)) o.skipped)

(** `march refactor ARGS`: its exit status. *)
let main (args : string list) : int =
  let rec options root dry_run rest = function
    | "--root" :: d :: tl -> options d dry_run rest tl
    | "--dry-run" :: tl -> options root true rest tl
    | x :: tl -> options root dry_run (x :: rest) tl
    | [] -> (root, dry_run, List.rev rest)
  in
  let root, dry_run, rest = options "" false [] args in
  let request =
    match rest with
    | [ "rename"; old_name; new_name; "--kind"; kind ] -> Some (Rename { old_name; new_name; kind; pattern = false })
    | [ "rename"; old_name; new_name; "--kind"; kind; "--pattern" ] -> Some (Rename { old_name; new_name; kind; pattern = true })
    | [ "move"; decl; dest ] -> Some (Move { decl; dest })
    | [ "replace"; pat; tmpl ] -> Some (Replace { pat; tmpl })
    | [ "fix" ] -> Some Fix
    | [ "bundle"; fn_name ] -> Some (Bundle { fn_name; record = None })
    | [ "bundle"; fn_name; "--record"; r ] -> Some (Bundle { fn_name; record = Some r })
    | _ -> None
  in
  match request with
  | Some r when root <> "" -> print_string (text (run ~root ~dry_run r)); 0
  | _ -> prerr_endline usage; 2
