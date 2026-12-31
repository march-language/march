(** Compiled archive tasks.

    `forge bastion.mcp` used to interpret the task's source on every run.  The
    interpreter first checks every module on the library path, which takes
    about ten seconds for an archive the size of Bastion.  A compiled task
    starts in milliseconds.

    So forge keeps the compiled program of a task whose [archive.task.NAME]
    section says [compile = true], once it has run it:

    - a task whose program is there runs it;
    - otherwise the task is interpreted, as before, and compiled in the
      background for the next run.  The first run is not made to wait;
    - a task that does not compile is interpreted every time, and is not
      compiled again for a day.

    Layout, under [<march home>/cas/tasks-v1/]:

    {v
    <key>/program      the compiled task
    <key>/failed       the task does not compile; compile.log says why
    <key>/building     a compile is running (a directory, so that making it
                       is atomic)
    v}

    The key covers everything the compiler reads: the compiler, its stdlib and
    runtime sources, the task's path, the library path, and every .march file
    on it.  An edit is a new key, so a running program is never overwritten.

    [FORGE_TASK_COMPILE=off] always interprets.  [FORGE_TASK_COMPILE=wait]
    compiles before the first run instead of behind it.
    [FORGE_MARCH_TRACE=1] says on stderr which of the two forge runs. *)

let version = "tasks-v1"
let env_var = "FORGE_TASK_COMPILE"

(* A [building] older than this was left by a compile that was killed. *)
let stale_build_seconds = 900.
let retry_failed_seconds = 86400.
let max_entries = 40

type mode = Background | Wait | Off

let mode () =
  match Sys.getenv_opt env_var with
  | Some ("off" | "0" | "no") -> Off
  | Some "wait" -> Wait
  | _ -> Background

let root () =
  match Toolchain.march_home () with
  | home ->
    let home = if Filename.is_relative home then Filename.concat (Sys.getcwd ()) home else home in
    Some (Filename.concat (Filename.concat home "cas") version)
  | exception Failure _ -> None

let trace msg =
  match Sys.getenv_opt "FORGE_MARCH_TRACE" with
  | Some v when v <> "" && v <> "0" -> prerr_endline ("forge: " ^ msg)
  | _ -> ()

let digest_file path = try Digest.to_hex (Digest.file path) with Sys_error _ -> "?"

(* [path=digest] of each file under the directories [dirs] with one of
   [exts].  The compiler walks a library directory recursively and passes over
   dot entries; so does this.  A directory reached twice is read once. *)
let digest_tree exts dirs =
  let seen = Hashtbl.create 64 in
  let rec walk acc dir =
    let real = try Unix.realpath dir with Unix.Unix_error _ -> dir in
    if Hashtbl.mem seen real then acc
    else begin
      Hashtbl.add seen real ();
      let names = try Sys.readdir dir with Sys_error _ -> [||] in
      Array.sort compare names;
      Array.fold_left (fun acc name ->
          let path = Filename.concat dir name in
          if name = "" || name.[0] = '.' || name = "_build" then acc
          else if (try Sys.is_directory path with Sys_error _ -> false) then walk acc path
          else if List.exists (Filename.check_suffix name) exts then
            (path ^ "=" ^ digest_file path) :: acc
          else acc)
        acc names
    end
  in
  List.rev (List.fold_left walk [] dirs)

let key ~toolchain_prefix ~stdlib ~lib_paths task_file =
  let toolchain =
    match stdlib with
    | None -> []
    | Some d ->
      digest_tree [ ".march" ] [ d ]
      @ digest_tree [ ".c"; ".h" ] [ Filename.concat (Filename.dirname d) "runtime" ]
  in
  let runtime_dir = Option.value ~default:"" (Sys.getenv_opt "MARCH_RUNTIME_DIR") in
  Digest.to_hex
    (Digest.string
       (String.concat "\x00"
          ([ version; Compiler_identity.compiler_identity ~toolchain_prefix; runtime_dir; task_file ]
           @ toolchain
           @ ("lib" :: lib_paths)
           @ ("files" :: digest_tree [ ".march" ] (Filename.dirname task_file :: lib_paths)))))

let age path =
  match Unix.stat path with
  | st -> Some (Unix.gettimeofday () -. st.Unix.st_mtime)
  | exception Unix.Unix_error _ -> None

let younger_than seconds path =
  match age path with Some a -> a < seconds | None -> false

let program_of dir = Filename.concat dir "program"

(* Compiles in [dir], so that the compiler's own .march/ does not appear in the
   project.  A compile that was killed (128 and up) says nothing about the
   task, so it leaves no [failed]. *)
let compile_script ~env_prefix ~dir task_file =
  Printf.sprintf
    "cd %s || exit 1\n\
     t=.build.$$\n\
     mkdir $t || exit 1\n\
     %snice -n 10 march --compile -o $t/program %s > compile.log 2>&1 < /dev/null\n\
     rc=$?\n\
     if [ $rc -eq 0 ] && mv -f $t/program program; then rm -f failed compile.log\n\
     elif [ $rc -lt 128 ]; then touch failed; fi\n\
     rm -rf $t .march\n\
     rmdir building 2>/dev/null\n\
     exit 0\n"
    (Filename.quote dir) env_prefix (Filename.quote task_file)

(* Run [script] on its own: not in the terminal's process group, so Ctrl-C
   stops the task only, and holding none of our stdin, stdout and stderr, which
   a caller may be reading until they close. *)
let detach script =
  flush stdout;
  flush stderr;
  match Unix.fork () with
  | 0 ->
    (try
       ignore (Unix.setsid ());
       let null = Unix.openfile "/dev/null" [ Unix.O_RDWR ] 0 in
       List.iter (Unix.dup2 null) [ Unix.stdin; Unix.stdout; Unix.stderr ];
       Unix.execv "/bin/sh" [| "/bin/sh"; "-c"; "(\n" ^ script ^ ") &" |]
     with _ -> Unix._exit 127)
  | pid -> (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ())
  | exception Unix.Unix_error _ -> ()

(* Remove the entries used least recently.  One that is being built stays. *)
let trim root =
  let entries =
    (try Array.to_list (Sys.readdir root) with Sys_error _ -> [])
    |> List.filter_map (fun name ->
        let dir = Filename.concat root name in
        Option.map (fun a -> (a, dir)) (age dir))
    |> List.sort compare
  in
  List.iteri (fun i (_, dir) ->
      if i >= max_entries
      && not (younger_than stale_build_seconds (Filename.concat dir "building"))
      then ignore (Sys.command ("rm -rf " ^ Filename.quote dir)))
    entries

let claim dir =
  let lock = Filename.concat dir "building" in
  if younger_than stale_build_seconds lock then false
  else begin
    (try Unix.rmdir lock with Unix.Unix_error _ -> ());
    match Unix.mkdir lock 0o755 with
    | () -> true
    | exception Unix.Unix_error _ -> false
  end

(** The compiled program to run for [task_file], or [None] to interpret it.
    [env_prefix] is the shell text that sets PATH, MARCH_LIB_PATH and
    MARCH_STDLIB for the compiler. *)
let find ~toolchain_prefix ~env_prefix ~stdlib ~lib_paths task_file : string option =
  match mode (), root () with
  | Off, _ | _, None -> None
  | mode, Some root ->
    (try
       let absolute p = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p in
       let dir =
         Filename.concat root
           (key ~toolchain_prefix ~stdlib ~lib_paths:(List.map absolute lib_paths) (absolute task_file)) in
       let program = program_of dir in
       let ready () = if Sys.file_exists program then Some program else None in
       match ready () with
       | Some _ as found ->
         (* Mark it used, for the trim. *)
         (try Unix.utimes dir 0.0 0.0 with Unix.Unix_error _ -> ());
         found
       | None when younger_than retry_failed_seconds (Filename.concat dir "failed") -> None
       | None ->
         Project.mkdir_p dir;
         trim root;
         let script = compile_script ~env_prefix ~dir (absolute task_file) in
         (match mode with
          | Wait -> ignore (Sys.command script); ready ()
          | _ -> if claim dir then detach script; None)
     with Unix.Unix_error _ | Sys_error _ -> None)
