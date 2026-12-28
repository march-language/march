(** forge interactive / forge i — launch REPL with project MARCH_LIB_PATH set *)

(** The shell command for the project REPL.  [entry] is [None] when the project
    has no entry module, in which case the REPL starts bare.

    Split out of [run] for the same reason as [Cmd_run.interp_command]: a unit
    test pins that the [[ffi]] flags are present, and that they come AFTER the
    entry file (an older `march` reads argv.(2) as the preload path, so a flag
    in that slot would break it). *)
let repl_command ~lib_path_env ~ffi_flags ~entry =
  match entry with
  | Some e ->
    Printf.sprintf "%s march repl %s%s" lib_path_env (Filename.quote e) ffi_flags
  | None -> Printf.sprintf "%s march%s" lib_path_env ffi_flags

let run_here () =
  match Project.load_optional () with
  | Error _ as e -> e
  | Ok None ->
    (* Outside a project: just launch the REPL bare *)
    let rc = Sys.command "march" in
    if rc = 0 then Ok ()
    else Error (Printf.sprintf "march REPL exited with code %d" rc)
  | Ok (Some proj) ->
    match Cmd_build.deps_preflight ~scope:(Cmd_build.build_scope ~release:false proj) proj with
    | Error _ as error -> error
    | Ok () ->
    (* Link the same FFI shims as `forge run` / `forge build` (see
       Cmd_run.run).  The REPL preloads the project entry through the
       interpreter, so without --ffi-c the compiler builds no shim .so and any
       extern from a dependency's [[ffi]] sources dies with "symbol not found
       for interpreter FFI".  The flags go AFTER the entry file so an older
       `march` — which reads argv.(2) as the preload file — still behaves
       exactly as before.  An [[ffi.rust]] crate is one of those flags
       (`--ffi-link <lib>.a`), which the interpreter force-loads. *)
    match Cmd_build.ffi_flags_full proj with
    | Error msg -> Error msg
    | Ok ffi_flags ->
    let lib_path_env = Cmd_build.lib_path_env proj ^ "MARCH_REPL_INTERP=1" in
    let entry = Result.to_option (Project.entry proj) in
    let cmd =
      repl_command ~lib_path_env ~ffi_flags
        ~entry
    in
    let rc = Sys.command cmd in
    if rc = 0 then Ok ()
    else Error (Printf.sprintf "march REPL exited with code %d" rc)

(** forge's part of a REPL the March program starts (forge/march/cmd_interactive.march):
    the dependency preflight and the FFI step.  The program reports a
    forge.toml that cannot be read. *)
let prepare () =
  match Project.load_optional () with
  | Error _ | Ok None -> Ok ""
  | Ok (Some proj) ->
    match Cmd_build.deps_preflight ~scope:(Cmd_build.build_scope ~release:false proj) proj with
    | Error _ as error -> error
    | Ok () -> Cmd_build.ffi_flags_full proj

let run () =
  match March_program.locate () with
  | None -> run_here ()
  | Some _ ->
    match prepare () with
    | Error e -> Error e
    | Ok ffi_flags ->
      match March_program.run_result ([ "interactive" ] @ (if ffi_flags = "" then [] else [ "--flags"; ffi_flags ])) with
      | Some r -> r
      | None -> run_here ()
