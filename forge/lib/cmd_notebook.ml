(** forge notebook — thin OCaml shim that delegates to the Scroll tool.

    Two subcommands:
      forge notebook [FILE.scrollmd] [-o FILE.html]   -- batch render to HTML
      forge notebook serve [FILE.scrollmd] [--port N] -- live server with WebSocket UI

    FILE.scrollmd is optional for `serve`: if omitted, a new temp notebook is created.
    If FILE.scrollmd is given but does not exist, it is created with a starter template.

    The batch renderer lives in forge/tasks/notebook.march, embedded at build time.
    The live server is the Scroll tool (https://github.com/march-language/scroll).
    Install it with: forge install scroll  *)

(* ------------------------------------------------------------------ *)
(* Stdlib / march binary discovery                                     *)
(* ------------------------------------------------------------------ *)

(* Shared with the archive-task path so the stdlib always comes from the same
   install as the `march` that runs -- a forge-exe-relative guess pairs the
   wrong generation's stdlib with a pinned toolchain. *)
let find_stdlib_dir () = Archive_store.find_stdlib_dir ()

(* Must agree with [find_stdlib_dir] above: the compiler and the stdlib have to
   come from one install. Prefer the resolved toolchain, and only then fall back
   to a march sitting beside forge, or PATH. *)
let find_march () =
  match Toolchain.march_command () with
  | Ok exe when not (Filename.is_relative exe) -> exe
  | _ ->
    let exe_dir = Filename.dirname Sys.executable_name in
    let sibling = Filename.concat exe_dir "march" in
    if Sys.file_exists sibling then sibling
    else "march"

(* ------------------------------------------------------------------ *)
(* Find the scroll archive task (installed via `forge install scroll`) *)
(* ------------------------------------------------------------------ *)

(** Return (task_file, lib_paths) for the scroll.serve archive task, or None. *)
let find_scroll_task () =
  Option.map (fun t -> Archive_store.(t.task_file, t.lib_paths))
    (Archive_store.find_task "scroll.serve")

(* ------------------------------------------------------------------ *)
(* Write embedded March source to a temp file                          *)
(* ------------------------------------------------------------------ *)

let write_temp content suffix =
  let tmp = Filename.temp_file "forge_notebook_" suffix in
  let oc = open_out tmp in
  output_string oc content;
  close_out oc;
  tmp

(* ------------------------------------------------------------------ *)
(* Build the environment prefix for the march invocation               *)
(* ------------------------------------------------------------------ *)

(* MARCH_STDLIB, not MARCH_LIB_PATH: the compiler loads every file under a
   MARCH_LIB_PATH directory as user code, so naming the stdlib there loads it a
   second time and each of its `derive`s is an overlapping_impl error. *)
let lib_path_prefix () =
  match find_stdlib_dir () with
  | None   -> ""
  | Some d -> Printf.sprintf "MARCH_STDLIB=%s " (Filename.quote d)

(* ------------------------------------------------------------------ *)
(* Batch render: forge notebook FILE.scrollmd [-o FILE.html]                *)
(* ------------------------------------------------------------------ *)

let render_here ~input ~output () =
  let input_path =
    if Filename.is_relative input then Filename.concat (Sys.getcwd ()) input
    else input
  in
  if not (Sys.file_exists input_path) then
    Error (Printf.sprintf "notebook file not found: %s" input_path)
  else begin
    let march = find_march () in
    let tmp   = write_temp Notebook_march_src.content ".march" in
    let output_path = match output with
      | Some p -> p
      | None   ->
        let base = Filename.remove_extension input_path in
        base ^ ".html"
    in
    let nb_env =
      Printf.sprintf "FORGE_NB_INPUT=%s FORGE_NB_OUTPUT=%s FORGE_NB_MARCH=%s"
        (Filename.quote input_path)
        (Filename.quote output_path)
        (Filename.quote march)
    in
    let cmd = Printf.sprintf "%s%s %s %s"
      (lib_path_prefix ()) nb_env (Filename.quote march) (Filename.quote tmp)
    in
    let rc = Sys.command cmd in
    (try Sys.remove tmp with Sys_error _ -> ());
    if rc = 0 then Ok ()
    else Error (Printf.sprintf "forge notebook exited with code %d" rc)
  end

(* ------------------------------------------------------------------ *)
(* Starter template for new notebooks                                  *)
(* ------------------------------------------------------------------ *)

let starter_template name =
  let title = if name = "" then "Untitled Notebook" else name in
  Printf.sprintf {|# %s

```march
println("Hello, March!")
```
|} title

(* ------------------------------------------------------------------ *)
(* Open browser at a URL (best-effort, non-blocking)                   *)
(* ------------------------------------------------------------------ *)

let open_browser url =
  let cmd = match Sys.os_type with
    | "Win32" -> Printf.sprintf "start %s" url
    | _ ->
      (* macOS: open; Linux: xdg-open *)
      Printf.sprintf "(open %s 2>/dev/null || xdg-open %s 2>/dev/null) &" url url
  in
  ignore (Sys.command cmd)

(* ------------------------------------------------------------------ *)
(* Live server: forge notebook serve [FILE.scrollmd] [--port N]             *)
(* ------------------------------------------------------------------ *)

(* ------------------------------------------------------------------ *)
(* Notebook-local project: ensure a forge.toml exists alongside the   *)
(* .scrollmd file so the notebook can have its own dependencies.      *)
(* ------------------------------------------------------------------ *)

(** Create a minimal forge.toml for a notebook if one doesn't exist. *)
let ensure_notebook_toml nb_path =
  let dir  = Filename.dirname nb_path in
  let base = Filename.remove_extension (Filename.basename nb_path) in
  let toml_path = Filename.concat dir "forge.toml" in
  if not (Sys.file_exists toml_path) then begin
    let content = Printf.sprintf
      {|[project]
name = "%s"
type = "notebook"

[deps]
|} base in
    let oc = open_out toml_path in
    output_string oc content;
    close_out oc;
    Printf.printf "created: %s\n%!" toml_path
  end;
  toml_path

(** The directory of the nearest forge.toml at or above [dir], if any. *)
let rec find_project_root dir =
  if Sys.file_exists (Filename.concat dir "forge.toml") then Some dir
  else
    let parent = Filename.dirname dir in
    if parent = dir then None else find_project_root parent

(** The project a notebook belongs to: the nearest forge.toml at or above the
    notebook's directory, so a notebook kept in a project's examples/ or
    notebooks/ folder runs against that project's own lib/ and dependencies. *)
let notebook_project nb_path =
  match find_project_root (Filename.dirname nb_path) with
  | None -> None
  | Some root -> Result.to_option (Project.load_from_dir root)

(** What a notebook's cells need to see: the project's lib/, every dependency
    (path, git and registry, walked transitively) and the dependency grants,
    resolved exactly as `forge build` resolves them. *)
type notebook_env = {
  root : string;              (* the directory cells run in *)
  lib_paths : string list;    (* added to the REPL's MARCH_LIB_PATH *)
  repl_args : string;         (* --ffi-c/--ffi-link flags for `march repl` *)
  grants_file : string option;  (* the MARCH_DEP_GRANTS file, if any dep is granted *)
}

let notebook_env_of_project proj =
  let lib_paths = Cmd_build.lib_paths proj in
  let grants_env =
    Cmd_build.dep_grants_env ~scope:(Cmd_build.build_scope ~release:false proj)
      ~lib_paths proj
  in
  (* The project's native code ([[ffi]] C sources, linked libraries,
     [[ffi.rust]] crates), exactly as `forge i` gives its REPL: without it a
     cell calling a dependency's `extern` (BLAS, a tokenizer) fails with
     "symbol not found for interpreter FFI".  A Rust build that fails leaves
     the notebook running without native code, with a warning. *)
  let repl_args = match Cmd_build.ffi_flags_full proj with
    | Ok flags -> flags
    | Error msg ->
      Printf.eprintf "warning: the notebook's cells will run without the project's native code: %s\n%!" msg;
      "" in
  { root = proj.Project.root; lib_paths; repl_args;
    grants_file = Cmd_build.dep_grants_file_of_env grants_env }

let serve_here ~input ~port ~no_open () =
  try
  match find_scroll_task () with
  | None ->
    Error
      "scroll is not installed.\n\
       Install it with: forge install scroll@/path/to/scroll\n\
       or: forge install scroll@https://github.com/march-language/scroll"
  | Some (task_file, lib_paths) ->
  (* Resolve the notebook path, creating the file if needed *)
  let (input_path, is_temp) = match input with
    | None ->
      (* No file given: create a temp notebook *)
      let tmp = Filename.temp_file "notebook_" ".scrollmd" in
      let oc = open_out tmp in
      output_string oc (starter_template "");
      close_out oc;
      (tmp, true)
    | Some p ->
      let abs = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p in
      (* Without `..`: the project is looked for in the directories above. *)
      let abs =
        match Unix.realpath (Filename.dirname abs) with
        | dir -> Filename.concat dir (Filename.basename abs)
        | exception Unix.Unix_error _ -> abs in
      if not (Sys.file_exists abs) then begin
        (* Create with starter template using the base name as title *)
        let name = Filename.remove_extension (Filename.basename abs) in
        (try Out_channel.with_open_bin abs (fun oc -> output_string oc (starter_template name))
         with Sys_error _ -> failwith (abs ^ ": cannot be written"));
        Printf.printf "created: %s\n%!" abs
      end;
      (abs, false)
  in
  (* The notebook's project: the enclosing forge.toml, or (for a notebook
     outside any project) a notebook-local one created beside it. *)
  let nb_env_info =
    if is_temp then None
    else begin
      (match find_project_root (Filename.dirname input_path) with
       | Some _ -> ()
       | None -> ignore (ensure_notebook_toml input_path));
      Option.map notebook_env_of_project (notebook_project input_path)
    end
  in
  let run_dir = match nb_env_info with
    | Some e -> e.root
    | None -> Filename.dirname input_path
  in
  (* The toolchain the project pins (.march-version), else the global one:
     the same `march` and stdlib `forge build` would use in that project. *)
  let march =
    match Toolchain.march_command ~cwd:run_dir () with
    | Ok exe when not (Filename.is_relative exe) -> exe
    | _ -> find_march ()
  in
  let stdlib_env = match Toolchain.stdlib_dir ~cwd:run_dir () with
    | Some d -> Printf.sprintf "MARCH_STDLIB=%s " (Filename.quote d)
    | None -> ""
  in
  let display_title = if is_temp then "Untitled Notebook" else Filename.basename input_path in
  (* Scroll is compiled against its own lib paths only; the project's paths
     reach the cells' REPL through FORGE_NB_LIB_PATH. *)
  let scroll_lib_env = match lib_paths with
    | [] -> ""
    | ps -> Printf.sprintf "MARCH_LIB_PATH=%s " (Filename.quote (String.concat ":" ps))
  in
  (* The grants likewise go to the REPL only (FORGE_NB_DEP_GRANTS): they
     name the project's dependencies, which Scroll's own compile never loads. *)
  let nb_lib_env = match nb_env_info with
    | Some { lib_paths = []; _ } | None -> ""
    | Some { lib_paths = ps; _ } ->
      Printf.sprintf "FORGE_NB_LIB_PATH=%s " (Filename.quote (String.concat ":" ps))
  in
  let grants_env = match nb_env_info with
    | Some { grants_file = Some f; _ } -> Printf.sprintf "FORGE_NB_DEP_GRANTS=%s " (Filename.quote f)
    | _ -> ""
  in
  (* Already shell-quoted flags; Scroll appends them to `march repl`. *)
  let repl_args_env = match nb_env_info with
    | Some { repl_args; _ } when String.trim repl_args <> "" ->
      Printf.sprintf "FORGE_NB_REPL_ARGS=%s " (Filename.quote (String.trim repl_args))
    | _ -> ""
  in
  let nb_env =
    Printf.sprintf "FORGE_NB_INPUT=%s FORGE_NB_PORT=%d FORGE_NB_MARCH=%s FORGE_NB_TITLE=%s FORGE_NB_ROOT=%s"
      (Filename.quote input_path)
      port
      (Filename.quote march)
      (Filename.quote display_title)
      (Filename.quote run_dir)
  in
  let cmd = Printf.sprintf "cd %s && %s%s%s%s%s%s %s %s"
    (Filename.quote run_dir) scroll_lib_env stdlib_env nb_lib_env grants_env repl_args_env nb_env
    (Filename.quote march) (Filename.quote task_file)
  in
  let url = Printf.sprintf "http://localhost:%d" port in
  if is_temp then begin
    Printf.printf "notebook:  Untitled (temp: %s)\n%!" input_path;
    Printf.printf "tip:       use Save in the browser to download, or Save As to write a .scrollmd file\n%!"
  end else
    Printf.printf "notebook:  %s\n%!" input_path;
  if not is_temp then Printf.printf "project:   %s\n%!" run_dir;
  Printf.printf "open:      %s\n%!" url;
  if not no_open then begin
    (* Small delay so the server starts before the browser hits it *)
    Unix.sleepf 0.5;
    open_browser url
  end;
  let rc = Sys.command cmd in
  (* Do NOT delete the temp notebook — user may have saved work into it *)
  if rc = 0 then Ok ()
  else Error (Printf.sprintf "forge notebook serve exited with code %d" rc)
  with Failure e -> Error e

(* ------------------------------------------------------------------ *)
(* The March program does both when there is one                       *)
(* (forge/march/cmd_notebook.march).                                   *)
(* ------------------------------------------------------------------ *)

let ran = function 0 -> Ok () | status -> exit status

let run_render ~input ~output () =
  if March_program.locate () = None then render_here ~input ~output ()
  else begin
    let renderer = write_temp Notebook_march_src.content ".march" in
    let status =
      March_program.run
        ([ "notebook-render"; renderer ] @ (match output with Some o -> [ "--output"; o ] | None -> []) @ [ "--"; input ]) in
    (try Sys.remove renderer with Sys_error _ -> ());
    match status with Some status -> ran status | None -> render_here ~input ~output ()
  end

let run_serve ~input ~port ~no_open () =
  match
    March_program.run
      ([ "notebook-serve"; "--port"; string_of_int port ] @ (if no_open then [ "--no-open" ] else [])
       @ (match input with Some i -> [ "--"; i ] | None -> []))
  with
  | Some status -> ran status
  | None -> serve_here ~input ~port ~no_open ()
