(** The commands that have moved to March (forge/march/, see its README).

    forge still parses the command line.  For a command that has moved it
    then runs the March program, `forge-march`, with the plain form of the
    command, and exits with its status.  The March program prints the
    command's output and its own `error: ...` line.

    Where the program is looked for:
    - [FORGE_MARCH_BIN], when set: a path, or [off] to run the OCaml code;
    - next to the forge executable (where `dune build` puts it);
    - in [../libexec] from the forge executable, symlinks followed (a release
      archive: scripts/build-forge-march.sh).

    forge has often loaded the project's forge.toml before it gets here, and
    printed the warnings for its unknown keys.  The program is told which
    manifests those were, in [FORGE_MARCH_WARNED] (paths joined by `:`), and
    stays quiet about them.

    [FORGE_MARCH_TRACE=1] prints `forge: running <program>` on stderr first.

    When it is not found, the caller runs the OCaml implementation of the
    plain forms (`forge tree`, `forge why PKG`, `forge licenses`, `forge clean`, `forge version`, `forge init`, `forge new`,
    `forge format`, `forge lint`, `forge toolchain list|which|pin|uninstall`, `forge check`, `forge run`, `forge compile`, `forge build`,
    `forge test`, `forge interactive`, `forge bench`, `forge audit`), kept until every way of
    shipping forge ships the program too; the two are held equal by
    forge/test/test_forge_march.ml.  `tree --cycles` and `why --explain` have
    no OCaml implementation: without the program they report that it is
    missing. *)

let env_var = "FORGE_MARCH_BIN"
let program_name = "forge-march"

let locate () : string option =
  match Sys.getenv_opt env_var with
  | Some "off" -> None
  | Some path when path <> "" -> Some path
  | _ ->
    (* The real path, as march does for its z3: a user's own symlink to forge
       (~/bin/forge) still finds the libexec/ of the install it points into. *)
    let exe = try Unix.realpath Sys.executable_name with _ -> Sys.executable_name in
    let dir = Filename.dirname exe in
    List.find_opt Sys.file_exists
      [ Filename.concat dir program_name;
        Filename.concat (Filename.concat (Filename.dirname dir) "libexec") program_name ]

(** The variable that carries MARCH_GRANT to the program.  MARCH_GRANT (from
    `forge run --grant`, or the person's environment) narrows the program the
    person runs.  forge-march is a March program too, so left in its
    environment the grant would narrow forge itself: `--grant IO.Console`
    refused it the right to start a process. *)
let grant_var = "FORGE_MARCH_GRANT"

(** The variable that tells the program where forge is, for [client_flag]. *)
let forge_var = "FORGE_MARCH_FORGE"

(** The variable that says what turned offline mode on, for the message that
    refuses a download (forge/march/offline.march). *)
let offline_var = "FORGE_MARCH_OFFLINE"

let program_env () =
  let has_name name kv = String.starts_with ~prefix:(name ^ "=") kv in
  let kept =
    List.filter (fun kv -> not (has_name "MARCH_GRANT" kv || has_name grant_var kv || has_name forge_var kv || has_name offline_var kv))
      (Array.to_list (Unix.environment ()))
  in
  let kept = (forge_var ^ "=" ^ Sys.executable_name) :: kept in
  let kept = if Net_gate.is_offline () then (offline_var ^ "=" ^ Net_gate.source ()) :: kept else kept in
  Array.of_list
    (match Sys.getenv_opt "MARCH_GRANT" with
     | Some g -> (grant_var ^ "=" ^ g) :: kept
     | None -> kept)

(* Run [bin] and wait for it.  While it runs, Ctrl-C and Ctrl-\ are left to it
   (a handler that does nothing: exec resets it to the default in the child),
   so forge does not return before a program it started has stopped. *)
let spawn bin args =
  let quiet s = Sys.signal s (Sys.Signal_handle (fun _ -> ())) in
  let old_int = quiet Sys.sigint in
  let old_quit = quiet Sys.sigquit in
  let interrupted = ref false in
  let status = Fun.protect
    ~finally:(fun () -> Sys.set_signal Sys.sigint old_int; Sys.set_signal Sys.sigquit old_quit)
    (fun () ->
       match
         Unix.create_process_env bin (Array.of_list (bin :: args)) (program_env ())
           Unix.stdin Unix.stdout Unix.stderr
       with
       | exception Unix.Unix_error (e, _, _) ->
         Printf.eprintf "forge: cannot run %s: %s\n%!" bin (Unix.error_message e);
         127
       | pid ->
         let rec wait () =
           try snd (Unix.waitpid [] pid) with Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
         in
         match wait () with
         | Unix.WEXITED n -> n
         | Unix.WSIGNALED n -> interrupted := n = Sys.sigint; 255
         | Unix.WSTOPPED _ -> 255)
  in
  (* Ctrl-C ended the program: it ends forge too, as it would have without
     the program (`forge watch` must not start the next build). *)
  if !interrupted then Unix.kill (Unix.getpid ()) Sys.sigint;
  status

(** Run the March program with [args].  [Some status] when it ran, [None]
    when there is no program to run. *)
let run (args : string list) : int option =
  match locate () with
  | None -> None
  | Some bin ->
    (match Sys.getenv_opt "FORGE_MARCH_TRACE" with
     | Some v when v <> "" && v <> "0" -> prerr_endline ("forge: running " ^ bin)
     | _ -> ());
    Unix.putenv "FORGE_MARCH_WARNED" (String.concat ":" (Project.warned_paths ()));
    flush stdout;
    flush stderr;
    Some (spawn bin args)

(** Who compares the project's dependencies with forge.lock before a command.
    [Checked]: forge has.  [Unchecked]: the program does ([--check-deps],
    forge/march/deps_check.march); with [quiet], what it says about downloads
    goes to stderr. *)
type deps = Checked | Unchecked of { quiet : bool }

(** {!run}, after the dependency check: the program's status. *)
let run_checked (deps : deps) (args : string list) : int option =
  match deps with
  | Checked -> run args
  | Unchecked { quiet } -> run (("--check-deps" :: (if quiet then [ "--quiet" ] else [])) @ args)

(** What the hidden command `forge --registry-client FILE [--quiet]` does.  The
    program runs it when it has to talk to the registry
    ([ForgeRegistry.client_path]): compile the client, or find the kept one, and
    write `ok <path>` or the error to FILE. *)
let client_flag = "--registry-client"

let write_client ~file ~quiet : unit =
  let text = match Registry_query.compile_client ~quiet () with Ok path -> "ok " ^ path | Error e -> e in
  Out_channel.with_open_bin file (fun oc -> output_string oc text)

(** [run_with_error args]: the program's status and what it wrote into the file
    named by `--error-file`: its error, about which it prints nothing. *)
let run_with_error ?(deps = Checked) (args : string list) : (int * string) option =
  match locate () with
  | None -> None
  | Some _ ->
    let file = Filename.temp_file "forge_error" ".txt" in
    let status = run_checked deps (args @ [ "--error-file"; file ]) in
    let text = try In_channel.with_open_bin file In_channel.input_all with Sys_error _ -> "" in
    (try Sys.remove file with Sys_error _ -> ());
    Option.map (fun n -> (n, text)) status

(** [run_result args]: like {!run}, for a command whose failure the caller
    handles as a value. *)
let run_result ?(deps = Checked) (args : string list) : (unit, string) result option =
  match run_with_error ~deps args with
  | None -> None
  | Some (0, _) -> Some (Ok ())
  | Some (_, text) when text <> "" -> Some (Error text)
  | Some (n, _) -> Some (Error (Printf.sprintf "%s ended with status %d" program_name n))

(** [run args], or [fallback ()] when there is no March program.  Exits with
    the program's status when that is not 0. *)
let run_or (args : string list) (fallback : unit -> unit) : unit =
  match run args with
  | None -> fallback ()
  | Some 0 -> ()
  | Some status -> exit status
