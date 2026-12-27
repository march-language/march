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
    `forge toolchain list|which|pin|uninstall`, `forge check`, `forge audit`), kept until every way of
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
    Some (Sys.command (String.concat " " (List.map Filename.quote (bin :: args))))

(** [run args], or [fallback ()] when there is no March program.  Exits with
    the program's status when that is not 0. *)
let run_or (args : string list) (fallback : unit -> unit) : unit =
  match run args with
  | None -> fallback ()
  | Some 0 -> ()
  | Some status -> exit status
