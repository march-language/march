(** The registry client, compiled once and kept.

    The client (`tasks/forge_registry.march`) must be a native binary: the
    interpreter's `Tls.*` builtins are stubs for unit tests, and real TLS runs
    only through `runtime/march_tls.c` in a compiled program. Every command that talks to a registry used to
    compile it to a temp file and delete it afterwards: about 1.4 s each time,
    and 17 s the first time with a new toolchain. It is now kept in
    [~/.march/cas/registry-client/<key>], where the key covers all that goes
    into it: its source, the compiler, and the stdlib and runtime sources.

    A kept binary can still stop working, for example when the OpenSSL it links
    to is removed by an upgrade, so each command runs its [selfcheck] action
    once before using it and compiles afresh if that fails. *)

let dir () =
  let home = try Sys.getenv "HOME" with Not_found -> "" in
  Filename.concat home (Filename.concat ".march" (Filename.concat "cas" "registry-client"))

let remove path = try Sys.remove path with Sys_error _ -> ()

(** Run [prog] with [args]/[env], killing its process group on [timeout]. *)
let run_with_timeout ?(stdout = Unix.stdout) ~timeout ~prog ~args ~env () =
  let pid = Unix.fork () in
  if pid = 0 then begin
    (try ignore (Unix.setsid ()) with Unix.Unix_error _ -> ());
    (try Unix.dup2 stdout Unix.stdout; Unix.execve prog (Array.of_list (prog :: args)) env
     with _ -> exit 127)
  end;
  let deadline = Unix.gettimeofday () +. timeout in
  let rec wait () =
    match Unix.waitpid [ Unix.WNOHANG ] pid with
    | 0, _ ->
      if Unix.gettimeofday () >= deadline then begin
        (try Unix.kill (- pid) Sys.sigkill with Unix.Unix_error _ -> ());
        (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ());
        `Timeout
      end else begin
        ignore (Unix.select [] [] [] 0.01);
        wait ()
      end
    | _, Unix.WEXITED n   -> `Exited n
    | _, Unix.WSIGNALED n -> `Signaled n
    | _, Unix.WSTOPPED _  -> wait ()
  in
  (try wait ()
   with Unix.Unix_error (Unix.ECHILD, _, _) -> `Exited 0)

let sibling_march () =
  let sibling = Filename.concat (Filename.dirname Sys.executable_name) "march" in
  if Sys.file_exists sibling then sibling else "march"

(* Names and bytes of the files in [dir] with one of [exts]. *)
let digest_dir dir exts =
  let names = try Sys.readdir dir with Sys_error _ -> [||] in
  Array.sort compare names;
  Array.to_list names
  |> List.filter (fun n -> List.exists (Filename.check_suffix n) exts)
  |> List.map (fun n ->
      n ^ "=" ^ (try Digest.to_hex (Digest.file (Filename.concat dir n))
                 with Sys_error _ -> "?"))

let key ~march ~toolchain_prefix ~stdlib =
  let sources =
    match stdlib with
    | None -> []
    | Some d ->
      (d :: digest_dir d [ ".march" ])
      @ digest_dir (Filename.concat (Filename.dirname d) "runtime") [ ".c"; ".h" ]
  in
  let march_digest =
    if Filename.is_relative march then ""
    else try Digest.to_hex (Digest.file march) with Sys_error _ -> "?"
  in
  Digest.to_hex
    (Digest.string
       (String.concat "\x00"
          (Registry_march_src.content :: march :: march_digest
           :: Compiler_identity.compiler_identity ~toolchain_prefix :: sources)))

let compile ~quiet ~march ~toolchain_prefix ~stdlib ~out =
  let src = Filename.temp_file "forge_registry_" ".march" in
  Fun.protect ~finally:(fun () -> remove src) (fun () ->
      Out_channel.with_open_bin src (fun oc ->
          output_string oc Registry_march_src.content);
      let stdlib_env =
        match stdlib with
        | None -> ""
        | Some p -> Printf.sprintf "MARCH_STDLIB=%s " (Filename.quote p)
      in
      let cmd =
        Printf.sprintf "%s%s%s --compile -o %s %s" toolchain_prefix stdlib_env
          (Filename.quote march) (Filename.quote out) (Filename.quote src) in
      let stdout = if quiet then Unix.stderr else Unix.stdout in
      match
        run_with_timeout ~stdout ~timeout:180.0 ~prog:"/bin/sh" ~args:[ "-c"; cmd ]
          ~env:(Unix.environment ()) ()
      with
      | `Exited 0 when Sys.file_exists out ->
        (try Unix.chmod out 0o700 with Unix.Unix_error _ -> ());
        Ok ()
      | `Timeout -> remove out; Error "registry client compilation timed out"
      | _ -> remove out; Error "registry client failed to compile")

let works binary =
  let env =
    Array.append
      (Array.of_list
         (List.filter (fun kv -> not (String.starts_with ~prefix:"FORGE_" kv))
            (Array.to_list (Unix.environment ()))))
      [| "FORGE_ACTION=selfcheck" |] in
  let null = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
  Fun.protect ~finally:(fun () -> Unix.close null) (fun () ->
      run_with_timeout ~stdout:null ~timeout:10.0 ~prog:binary ~args:[] ~env () = `Exited 0)

(* Drop clients no command has used for a month: their toolchain is gone. *)
let prune ~keep =
  let d = dir () in
  Array.iter (fun n ->
      let p = Filename.concat d n in
      if p <> keep then
        match Unix.stat p with
        | st when Unix.time () -. st.Unix.st_mtime > 30. *. 86400. -> remove p
        | _ -> ()
        | exception Unix.Unix_error _ -> ())
    (try Sys.readdir d with Sys_error _ -> [||])

(* Several uses in one command check and hash once. *)
let ready : string option ref = ref None

(** Path of a working client, compiled if there is none. The caller must not
    delete it. Callers ask [Net_gate] first: this never touches the network, but
    offline there is no use for it. *)
let get ?(quiet = false) () =
  match !ready with
  | Some p when Sys.file_exists p -> Ok p
  | _ ->
    let toolchain_prefix =
      match Toolchain.path_prefix () with Ok p -> p | Error _ -> "" in
    let stdlib = Archive_store.find_stdlib_dir () in
    let march = sibling_march () in
    let final = Filename.concat (dir ()) (key ~march ~toolchain_prefix ~stdlib) in
    let found p = ready := Some p; Ok p in
    if Sys.file_exists final && works final then begin
      (try Unix.utimes final 0. 0. with Unix.Unix_error _ -> ());
      found final
    end else begin
      Printf.fprintf (if quiet then stderr else Stdlib.stdout)
        "  compiling the registry client (once per toolchain)...\n%!";
      Project.mkdir_p (dir ());
      (* Compile beside the final name, then rename: another forge never sees
         half a binary. If the directory can't be written, use a temp file. *)
      let staged =
        Filename.concat (dir ()) (Printf.sprintf ".tmp-%d-%d" (Unix.getpid ()) (Random.bits ())) in
      let writable =
        match open_out_bin staged with
        | oc -> close_out oc; remove staged; true
        | exception Sys_error _ -> false in
      let out = if writable then staged else Filename.temp_file "forge_registry_bin_" "" in
      match compile ~quiet ~march ~toolchain_prefix ~stdlib ~out with
      | Error e -> Error e
      | Ok () when not writable -> at_exit (fun () -> remove out); found out
      | Ok () ->
        match Sys.rename out final with
        | () -> prune ~keep:final; found final
        | exception Sys_error e -> remove out; Error ("registry client: " ^ e)
    end
