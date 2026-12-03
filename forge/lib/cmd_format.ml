(** forge format [--check] — delegate to march fmt *)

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
    end else begin
      let check_flag = if check then " --check" else "" in
      let files_str  = String.concat " " (List.map Filename.quote files) in
      let cmd = Printf.sprintf "march fmt%s %s" check_flag files_str in
      let rc  = Sys.command cmd in
      if rc = 0 then Ok ()
      else Error (Printf.sprintf "march fmt exited with code %d" rc)
    end
