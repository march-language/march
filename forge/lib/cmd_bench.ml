(** forge bench [<name>] — compile and run benchmarks under bench/.

    Each `bench/*.march` (a standalone program with `main()`) is a benchmark,
    named by its filename stem. Built at --opt 2 (release) through the resolved
    toolchain, run, and timed. Output is a table or `--json` for CI tracking. *)

(* --- pure helpers (unit-tested) --- *)

let bench_name path = Filename.remove_extension (Filename.basename path)

let matches ~filter name =
  filter = "" ||
  (let nl = String.length name and fl = String.length filter in
   let rec at i = i + fl <= nl && (String.sub name i fl = filter || at (i + 1)) in
   at 0)

(* [results] are (name, seconds, ok). *)
let format_results results ~json =
  if json && results = [] then "[]"
  else if json then
    let item (n, s, ok) =
      Printf.sprintf "  {\"name\": %s, \"seconds\": %.6f, \"ok\": %b}" (Json_text.quoted n) s ok
    in
    "[\n" ^ String.concat ",\n" (List.map item results) ^ "\n]"
  else
    let row (n, s, ok) =
      if ok then Printf.sprintf "  %-28s %.3fs" n s
      else Printf.sprintf "  %-28s FAILED" n
    in
    String.concat "\n" (List.map row results)

(* --- runner --- *)

let discover root =
  let dir = Filename.concat root "bench" in
  if not (Sys.file_exists dir && Sys.is_directory dir) then []
  else
    Sys.readdir dir |> Array.to_list
    |> List.filter (fun f -> Filename.check_suffix f ".march")
    |> List.sort compare
    |> List.map (fun f -> (bench_name f, Filename.concat dir f))

(** [f ()], with stdout going to stderr when [json]: the compiler, cargo and
    the benchmarks print there, and with `--json` only the report may. *)
let aside ~json f =
  if not json then f ()
  else begin
    flush stdout;
    let saved = Unix.dup ~cloexec:true Unix.stdout in
    Unix.dup2 Unix.stderr Unix.stdout;
    Fun.protect f
      ~finally:(fun () ->
        flush stdout;
        Unix.dup2 saved Unix.stdout;
        Unix.close saved)
  end

let run_here ?(filter = "") ?(json = false) () =
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    let benches =
      discover proj.Project.root |> List.filter (fun (n, _) -> matches ~filter n)
    in
    if benches = [] then begin
      aside ~json (fun () ->
        Printf.printf "no benchmarks found in bench/%s\n%!"
          (if filter = "" then "" else Printf.sprintf " matching %S" filter));
      if json then print_endline (format_results [] ~json);
      Ok ()
    end
    else begin
      let measured =
        aside ~json @@ fun () ->
      match Cmd_build.deps_preflight
              ~scope:(Cmd_build.build_scope ~release:false proj) proj with
      | Error e -> Error e
      | Ok () ->
      (* The same [[ffi]] / [[ffi.rust]] flags `forge build`/`run`/`test` pass,
         computed once (it may run `cargo build`); an error aborts the run. *)
      match Cmd_build.ffi_flags_full proj with
      | Error e -> Error e
      | Ok ffi_flags ->
      let lib_path_env = Cmd_build.lib_path_env proj in
      let out_dir = Filename.concat proj.Project.root ".march/bench" in
      Project.mkdir_p out_dir;
      Ok
        (List.map (fun (name, path) ->
          let bin = Filename.concat out_dir name in
          Printf.eprintf "  compiling %s ...\n%!" name;
          let (crc, _, _) =
            Cmd_build.compile_entry ~lib_path_env ~ffi_flags ~output:bin ~release:true ~dump_phases:false
              ~pin_main:proj.Project.pin_main path
          in
          if crc <> 0 then (name, 0.0, false)
          else begin
            let t0 = Unix.gettimeofday () in
            let rrc = Sys.command (Filename.quote bin) in
            (name, Unix.gettimeofday () -. t0, rrc = 0)
          end)
          benches)
      in
      match measured with
      | Error e -> Error e
      | Ok results ->
      print_string (format_results results ~json);
      print_newline ();
      if List.for_all (fun (_, _, ok) -> ok) results then Ok ()
      else Error "some benchmarks failed"
    end

(** forge's part of a run the March program finishes (forge/march/cmd_bench.march):
    the dependency preflight and the FFI step, when there is a benchmark to
    run.  The program reports a forge.toml that cannot be read. *)
let prepare ~filter ~json () =
  aside ~json @@ fun () ->
  match Project.load () with
  | Error _ -> Ok (March_program.Checked, "")
  | Ok proj ->
    if not (List.exists (fun (n, _) -> matches ~filter n) (discover proj.Project.root)) then Ok (March_program.Checked, "")
    else
      Result.map
        (function
          | March_program.Unchecked check, flags -> (March_program.Unchecked (fun () -> aside ~json check), flags)
          | checked -> checked)
        (Cmd_build.before_handover proj)

let run ?(filter = "") ?(json = false) () =
  match March_program.locate () with
  | None -> run_here ~filter ~json ()
  | Some _ ->
    match prepare ~filter ~json () with
    | Error e -> Error e
    | Ok (deps, ffi_flags) ->
      match
        March_program.run_result ~deps
          ([ "bench" ] @ (if json then [ "--json" ] else [])
           @ (if ffi_flags = "" then [] else [ "--flags"; ffi_flags ])
           @ (if filter = "" then [] else [ "--filter"; filter ]))
      with
      | Some r -> r
      | None -> run_here ~filter ~json ()
