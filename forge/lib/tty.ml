(** Prompts on the controlling terminal for `forge login` (forgepm
    specs/2026-12-04-forge-login-key-expiry.md §6.1, §14.4).

    Every prompt reads and writes /dev/tty, never stdin/stdout, so an answer
    can't come from a pipe, a file, argv or the environment, and never lands
    in captured output. With no controlling terminal (an agent's
    non-interactive shell, CI, a pipe) [open_tty] fails and login refuses to
    run: there is deliberately no other way in. [~secret:true] turns echo off,
    for any future prompt that needs it. *)

let no_tty_msg =
  "forge login needs an interactive terminal: run it yourself in Terminal.app, \
   iTerm2 or another terminal, not through an agent, a pipe or CI. (In CI, set \
   FORGE_TOKEN instead.)"

(** Overridable for tests: FORGE_TEST_TTY_PATH points at a path that doesn't
    exist to simulate "no controlling terminal". Only ever makes opening a TTY
    harder, never easier: a non-tty file is still refused by [isatty]. *)
let tty_path () =
  match Sys.getenv_opt "FORGE_TEST_TTY_PATH" with
  | Some p when p <> "" -> p
  | _ -> "/dev/tty"

let open_tty () =
  match Unix.openfile (tty_path ()) [ Unix.O_RDWR; Unix.O_CLOEXEC ] 0 with
  | fd ->
    if Unix.isatty fd then Ok fd
    else begin Unix.close fd; Error no_tty_msg end
  | exception Unix.Unix_error _ -> Error no_tty_msg

let write_all fd s =
  let b = Bytes.of_string s in
  let rec go off =
    if off < Bytes.length b then
      go (off + Unix.write fd b off (Bytes.length b - off))
  in
  go 0

(** Read up to a newline, byte by byte (no buffering past the line). *)
let read_line_fd fd =
  let buf = Buffer.create 64 in
  let one = Bytes.create 1 in
  let rec go () =
    match Unix.read fd one 0 1 with
    | 0 -> if Buffer.length buf = 0 then None else Some (Buffer.contents buf)
    | _ ->
      let c = Bytes.get one 0 in
      if c = '\n' then Some (Buffer.contents buf)
      else begin
        if c <> '\r' then Buffer.add_char buf c;
        go ()
      end
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> go ()
  in
  go ()

(** Prompt and read one line. With [~secret:true] echo is off while reading,
    and restored afterwards even on Ctrl-C. *)
let prompt fd ?(secret = false) text =
  write_all fd text;
  if not secret then
    (match read_line_fd fd with
     | Some l -> Ok (String.trim l)
     | None -> Error "no input")
  else begin
    let saved = Unix.tcgetattr fd in
    let restore () =
      (try Unix.tcsetattr fd Unix.TCSANOW saved with Unix.Unix_error _ -> ());
      (try write_all fd "\n" with Unix.Unix_error _ -> ())
    in
    let prev_int =
      Sys.signal Sys.sigint
        (Sys.Signal_handle (fun _ -> restore (); exit 130))
    in
    Fun.protect
      ~finally:(fun () -> restore (); Sys.set_signal Sys.sigint prev_int)
      (fun () ->
         Unix.tcsetattr fd Unix.TCSANOW { saved with Unix.c_echo = false };
         match read_line_fd fd with
         | Some l -> Ok l
         | None -> Error "no input")
  end
