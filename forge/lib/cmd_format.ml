(** forge format [--check] [--stdin].

    Formats in-process with [March_format] -- the same formatter, and the
    same round-trip check, as [march fmt].  It used to shell out to whatever
    [march] was first on PATH, which could be a release older than this
    forge: on 2026-12-05 that was a v0.5.0 with no round-trip check at all,
    and it wrote a file that no longer parsed over forgepm's
    [web/pages.march] while dropping comments across the project.

    This is the fallback: forge runs the March program for this command when
    it has one (forge/march/cmd_format.march, on selfhost/format.march), and
    forge/test/test_forge_march.ml holds the two equal.  A change here is a
    change there. *)

let collect_march_files dir =
  let rec go ancestors dir =
    if not (Sys.file_exists dir) then []
    else
    match (if Sys.is_directory dir then March_fswalk.Fswalk.enter ancestors dir else Some ancestors) with
    | None -> []
    | Some ancestors ->
      List.sort compare (Array.to_list (Sys.readdir dir))
      |> List.concat_map (fun name ->
          let path = Filename.concat dir name in
          if Sys.is_directory path then
            go ancestors path
          else if Filename.check_suffix name ".march" then
            [path]
          else [])
  in
  go March_fswalk.Fswalk.root dir

let read_file path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
    really_input_string ic (in_channel_length ic))

(** Replace [path]'s contents through a temporary file and a rename, so an
    interrupted write never leaves half a file. *)
let write_file_atomic path contents =
  let tmp = path ^ ".fmt.tmp" in
  let perm = try (Unix.stat path).Unix.st_perm with Unix.Unix_error _ -> 0o644 in
  let oc = open_out_gen [Open_wronly; Open_creat; Open_trunc; Open_binary] perm tmp in
  (try output_string oc contents; close_out oc
   with e -> close_out_noerr oc; (try Sys.remove tmp with _ -> ()); raise e);
  Unix.rename tmp path

type outcome =
  | Unchanged
  | Changed of string          (** the formatted text *)
  | Not_parsed of string       (** the parse diagnostics, rendered *)
  | Refused of string          (** a formatter bug: why the output was refused *)

(** Format one file's text.  Output that does not re-parse to the same
    program, or that loses a comment, is [Refused]: it is never written. *)
let format_text ~filename src =
  match March_format.Format.format_source_checked ~filename src with
  | exception e -> Refused ("the formatter raised " ^ Printexc.to_string e)
  | Ok formatted -> if formatted = src then Unchanged else Changed formatted
  | Error why ->
    (* [format_source_checked] reports both a source that does not parse
       and output that fails the round-trip check; tell them apart. *)
    match March_parser.Parse.module_ ~filename src with
    | Error _ -> Not_parsed why
    | Ok _ -> Refused why

(** Format [files] in place (or, with [check], only report the ones that are
    not formatted).  A file that does not parse, or whose formatted output
    fails the round-trip check, is left exactly as it was. *)
let format_files ~check files =
  let unformatted = ref 0 and failed = ref 0 in
  List.iter (fun f ->
    match format_text ~filename:f (read_file f) with
    | Unchanged -> ()
    | Changed formatted ->
      if check then begin
        Printf.eprintf "%s: not formatted\n%!" f; incr unformatted
      end else begin
        write_file_atomic f formatted;
        Printf.printf "formatted %s\n%!" f
      end
    | Not_parsed diags ->
      Printf.eprintf "%s\n%s: does not parse; left unchanged\n%!" diags f; incr failed
    | Refused why ->
      Printf.eprintf
        "%s: not formatted: %s. This is a formatter bug; the file was left \
         unchanged.\n%!" f why;
      incr failed) files;
  if !failed > 0 then
    Error (Printf.sprintf "%d file(s) could not be formatted (left unchanged)" !failed)
  else if check && !unformatted > 0 then
    Error (Printf.sprintf "%d file(s) not formatted" !unformatted)
  else Ok ()

let run ~check ~stdin =
  if stdin then begin
    let buf = Buffer.create 4096 in
    (try while true do Buffer.add_char buf (input_char Stdlib.stdin) done
     with End_of_file -> ());
    let src = Buffer.contents buf in
    (* Unparseable input is echoed unchanged.  Output that fails the
       round-trip check (it does not re-parse to the same program) is a
       formatter bug: echo the input, so nothing is lost, and fail. *)
    match March_format.Format.format_source_result ~filename:"<stdin>" src with
    | exception _ | Error _ -> print_string src; Ok ()
    | Ok formatted ->
      match March_format.Format.verify_format ~filename:"<stdin>" ~src formatted with
      | Ok () -> print_string formatted; Ok ()
      | Error why ->
        print_string src;
        Error (Printf.sprintf
                 "not formatted: %s. This is a formatter bug; the input is \
                  printed unchanged." why)
  end else
  match Project.load () with
  | Error msg -> Error msg
  | Ok proj ->
    let dirs = [
      Filename.concat proj.Project.root "lib";
      Filename.concat proj.Project.root "test";
    ] in
    let files = List.concat_map collect_march_files dirs in
    if files = [] then begin
      Printf.printf "no .march files found\n%!";
      Ok ()
    end else format_files ~check files
