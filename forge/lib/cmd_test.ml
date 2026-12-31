(** forge test — discover and compile+run test files via the compile pipeline.

    `forge test` compiles lib/ + test/ together using `march --compile --test`,
    producing a standalone test-runner binary that uses the same CAS as
    `forge build`.  The test binary accepts --verbose / -v and --filter=PATTERN
    at runtime.

    Fallback: when MARCH_TEST_INTERPRETER=1 is set in the environment, the old
    interpreter path (`march test`) is used instead. *)

let is_test_file name =
  (String.length name > 5 && String.sub name 0 5 = "test_"
   && Filename.check_suffix name ".march")
  || Filename.check_suffix name "_test.march"

let find_test_files dir =
  let rec go ancestors dir =
  match March_fswalk.Fswalk.enter ancestors dir with
  | None -> []
  | Some ancestors ->
  List.sort compare (Array.to_list (Sys.readdir dir))
  |> List.concat_map (fun entry ->
    let path = Filename.concat dir entry in
    if Sys.file_exists path && Sys.is_directory path then
      go ancestors path
    else if is_test_file entry then [path]
    else [])
  in
  go March_fswalk.Fswalk.root dir

(** Expand any directories in [paths] to their test files; keep plain files as-is. *)
let expand_paths paths =
  List.concat_map (fun p ->
    if Sys.file_exists p && Sys.is_directory p then find_test_files p
    else [p]
  ) paths

(** The [.march] files under [dir], recursively, that are not test files:
    fixtures and helpers the test modules use. *)
let find_helper_files dir =
  let rec go ancestors dir =
  match March_fswalk.Fswalk.enter ancestors dir with
  | None -> []
  | Some ancestors ->
  List.sort compare (Array.to_list (Sys.readdir dir))
  |> List.concat_map (fun entry ->
    let path = Filename.concat dir entry in
    if Sys.file_exists path && Sys.is_directory path then go ancestors path
    else if Filename.check_suffix entry ".march" && not (is_test_file entry) then [path]
    else [])
  in
  go March_fswalk.Fswalk.root dir

let real p = try Unix.realpath p with Unix.Unix_error _ -> p

(** [path] relative to [dir] (both made real), or [None] when it is not under it. *)
let relative_to dir path =
  let d = real dir and p = real path in
  let dl = String.length d in
  if String.length p > dl + 1 && String.sub p 0 dl = d && p.[dl] = '/'
  then Some (String.sub p (dl + 1) (String.length p - dl - 1))
  else None

(** When [requested] names only some of [test_dir]'s test files, the compiled
    run should not see the rest: every [.march] file on MARCH_LIB_PATH is
    loaded and [--test] runs every test it loaded, so naming one file used to
    compile and run the whole suite.  This stages, in [stage_dir] (emptied
    first), a symlink to each requested test file and to every helper (a
    non-test [.march] file) at its path relative to [test_dir], and answers
    the staged entry for the first requested file.  [None]: run [test_dir] as
    it is (every test file requested, or one outside [test_dir]). *)
let stage_selected_tests ~test_dir ~stage_dir (requested : string list) : string option =
  if requested = [] || not (Sys.file_exists test_dir && Sys.is_directory test_dir) then None
  else
    let all = List.map real (find_test_files test_dir) in
    let rels = List.map (relative_to test_dir) requested in
    let wanted = List.sort_uniq compare (List.map real requested) in
    if List.exists Option.is_none rels
       || List.length wanted >= List.length all
       || not (List.for_all (fun w -> List.mem w all) wanted) then None
    else begin
      let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote stage_dir)) in
      let link rel =
        let target = Filename.concat stage_dir rel in
        let rec mkdirs d =
          if not (Sys.file_exists d) then begin mkdirs (Filename.dirname d); Unix.mkdir d 0o755 end in
        mkdirs (Filename.dirname target);
        if not (Sys.file_exists target) then Unix.symlink (real (Filename.concat test_dir rel)) target;
        target
      in
      let entries = List.map (fun r -> link (Option.get r)) rels in
      List.iter (fun h -> Option.iter (fun r -> ignore (link r)) (relative_to test_dir h))
        (find_helper_files test_dir);
      Some (List.hd entries)
    end

let find_test_dir () =
  let test_dir_of_root root = Filename.concat root "test" in
  match Project.load_optional () with
  | Error _ as e -> e
  | Ok (Some proj) -> Ok (Some (test_dir_of_root proj.Project.root))
  | Ok None ->
    let cwd_test = test_dir_of_root (Sys.getcwd ()) in
    if Sys.file_exists cwd_test && Sys.is_directory cwd_test then Ok (Some cwd_test)
    else Ok None

(** Compile and run test files using the compile pipeline (march --compile --test).
    [entry] is the single test entrypoint file (the one with test blocks).
    [lib_path_env] is the MARCH_LIB_PATH prefix (same as forge build).
    [seed] forwards to property tests via MARCH_PROP_SEED env var. *)
let invoke_compiled ?(verbose=false) ?(filter="") ?(seed="") ?(skip_properties=false) ?(release=false) ?(ffi_flags="") ~lib_path_env ~output test_entry =
  let verbose_flag = if verbose then " --verbose" else "" in
  let filter_flag  = if filter = "" then ""
                     else Printf.sprintf " --filter=%s" (Filename.quote filter) in
  let seed_env = if seed = "" then ""
                 else Printf.sprintf "MARCH_PROP_SEED=%s " (Filename.quote seed) in
  let skip_env = if skip_properties then "MARCH_SKIP_PROPERTIES=1 " else "" in
  (* Tests are a dev build by default (the compiler's own default: the program
     at -O0, the cached runtime at -O2; see Cmd_build.compile_flags); --release
     enables -O2.  The CAS cache stores separate artifacts for each level. *)
  let opt_flag = if release then " --opt 2" else "" in
  (* Build: compile test entry with --compile --test.  [ffi_flags] carries the
     [[ffi]] C sources / link flags (and any [[ffi.rust]] archive) so the test
     binary links the same native shims as `forge build` — without them the
     link fails on undefined FFI symbols. *)
  let build_cmd =
    Printf.sprintf "%smarch --compile --test%s -o %s%s %s"
      lib_path_env opt_flag (Filename.quote output) ffi_flags (Filename.quote test_entry)
  in
  let build_rc = Sys.command build_cmd in
  if build_rc <> 0 then
    Error (Printf.sprintf "test compilation failed (exit %d)" build_rc)
  else begin
    (* On macOS, ad-hoc-sign the freshly-linked binary so that Gatekeeper
       doesn't block exec() while the scanning daemon catches up. *)
    let _ = Sys.command (Printf.sprintf "codesign --sign - --force %s 2>/dev/null" (Filename.quote output)) in
    (* Run the compiled test binary *)
    let run_cmd = Printf.sprintf "%s%s%s%s%s" skip_env seed_env (Filename.quote output) verbose_flag filter_flag in
    let run_rc = Sys.command run_cmd in
    if run_rc = 0 then Ok ()
    else Error (Printf.sprintf "tests failed (exit %d)" run_rc)
  end

(** Interpreter fallback: invoke `march test` directly.
    Used when MARCH_TEST_INTERPRETER=1. [ffi_flags] carries the [[ffi]] C
    sources / link flags (same shape as [Cmd_build.ffi_flags_full]) so tests
    that call into native FFI shims (e.g. depot's sqlite shim) can resolve
    march runtime symbols under the interpreter — without them, the shim is
    never dlopened and any extern call into it fails at runtime. *)
let invoke_march_interp ?(verbose=false) ?(filter="") ?(coverage=false) ?(seed="") ?(skip_properties=false) ?(ffi_flags="") ~lib_path_env files =
  let verbose_flag  = if verbose  then " --verbose"  else "" in
  let coverage_flag = if coverage then " --coverage" else "" in
  let filter_flag   = if filter = "" then ""
                      else Printf.sprintf " --filter=%s" (Filename.quote filter) in
  let seed_flag     = if seed = "" then ""
                      else Printf.sprintf " --seed=%s" (Filename.quote seed) in
  let skip_flag     = if skip_properties then " --skip-properties" else "" in
  let files_str = String.concat " " (List.map Filename.quote files) in
  let cmd = Printf.sprintf "%smarch test%s%s%s%s%s%s %s"
      lib_path_env verbose_flag coverage_flag filter_flag seed_flag skip_flag ffi_flags files_str in
  let rc = Sys.command cmd in
  if rc = 0 then Ok ()
  else Error (Printf.sprintf "test run failed (exit %d)" rc)

(** The value of a MARCH_LIB_PATH assignment in a shell command. *)
let quoted_paths paths = String.concat ":" (List.map Filename.quote paths)

(** Build the MARCH_LIB_PATH prefix string and test output path for a project.
    Test scope: [deps] + [dev-deps] + [test-deps] (not [dev-only-deps]).

    [lib_path_env] is prefixed with the resolved toolchain's PATH (project
    .march-version pin, else global) — same as [Cmd_build.lib_path_env] —
    so the bare `march` invoked below resolves to the pinned version instead
    of whatever `march` happens to be ambient on PATH.

    The fourth element is the prefix that goes before [MARCH_LIB_PATH=]: the
    toolchain's PATH entry and, when the project grants a dep in the test
    scope, [MARCH_DEP_GRANTS] (see {!Cmd_build.dep_grants_env}).  A caller
    that rebuilds MARCH_LIB_PATH (test/ appended, or src/) puts it in front,
    so the grants hold there too. *)
let project_env proj =
  let lib_dir    = Filename.concat proj.Project.root "lib" in
  let config_dir = Filename.concat proj.Project.root "config" in
  let test_scope_deps =
    proj.Project.deps @ proj.Project.dev_deps @ proj.Project.test_deps in
  (* Walk the graph transitively, exactly as [Cmd_build.lib_path_env] does:
     a dep's own prod deps must be on MARCH_LIB_PATH too, or a test calling
     into a transitive dep's module fails with "Unknown module ..." while the
     identical call in lib/ typechecks under `forge build`/`forge check`. *)
  (* Same version-aware coordinates as the build path: without them a
     version-keyed dep directory is only found by Project.dep_cache_dir's
     fallbacks, so a project with two cached versions of one dep would drop it
     from the test MARCH_LIB_PATH entirely. *)
  let coords = Project.dep_coords ~project_root:proj.Project.root in
  let visited = Hashtbl.create 16 in
  let transitive_deps =
    Cmd_build.collect_transitive_deps ~coords visited
      (proj.Project.root, test_scope_deps) in
  let dep_lib_paths = List.concat_map
    (fun (root, dep_name, dep) -> Cmd_build.dep_to_lib_paths ~coords ~root (dep_name, dep))
    transitive_deps in
  let gen_dir = Filename.concat proj.Project.root ".forge/generated" in
  let all_lib_paths =
    dep_lib_paths @ Cmd_build.collect_lib_dirs lib_dir
    @ (if Sys.file_exists gen_dir then [gen_dir] else [])
    @ (if Sys.file_exists config_dir then [config_dir] else [])
  in
  let toolchain_pfx = match Toolchain.path_prefix () with Ok p -> p | Error _ -> "" in
  let env_pfx =
    toolchain_pfx
    ^ Cmd_build.dep_grants_env ~scope:test_scope_deps ~lib_paths:all_lib_paths proj in
  let lib_path_env =
    Printf.sprintf "%sMARCH_LIB_PATH=%s " env_pfx (quoted_paths all_lib_paths) in
  (* Test binary goes in .march/build/test/ — same CAS root as forge build. *)
  let test_build_dir =
    Filename.concat proj.Project.root
      (Filename.concat ".march" (Filename.concat "build" "test"))
  in
  Project.mkdir_p test_build_dir;
  let output = Filename.concat test_build_dir (proj.Project.name ^ "_test") in
  (lib_path_env, output, all_lib_paths, env_pfx)

(** [--reflection-parity] (refinement reflection §9.2, D16, opt-in): the
    parity net over the project's reflected functions.  Each source file of
    the project ([lib/] and [src/]) is checked with
    `march --check --reflect-parity`, which compares every reflected
    function's logic definition with the interpreter on generated inputs
    (boundary Ints included) and exits 1 on a mismatch or an interpreter
    failure.  The `parity` lines are printed per file.  A file whose check
    itself fails is reported as a check failure, not as parity RED; a run in
    which no file compared any input fails as "compared nothing". *)
let project_sources root =
  List.concat_map
    (fun d ->
      let dir = Filename.concat root d in
      if Sys.file_exists dir && Sys.is_directory dir then
        let rec walk ancestors dir =
          match March_fswalk.Fswalk.enter ancestors dir with
          | None -> []
          | Some ancestors ->
          List.sort compare (Array.to_list (Sys.readdir dir))
          |> List.concat_map (fun e ->
                 let p = Filename.concat dir e in
                 (* A dangling link is no source file, and [Sys.is_directory]
                    raises on it. *)
                 if not (Sys.file_exists p) then []
                 else if Sys.is_directory p then walk ancestors p
                 else if Filename.check_suffix e ".march" then [ p ]
                 else [])
        in
        walk March_fswalk.Fswalk.root dir
      else [])
    [ "lib"; "src" ]

let run_reflection_parity ~lib_path_env (files : string list) : (unit, string) result =
  (* One run per file, output and exit code both kept: a nonzero exit is a
     parity verdict only when the net said so (`parity: RED`, printed just
     before its exit 1); any other failure is the ordinary check failing
     (a type error, a refinement violation), reported as that (review round
     1 of reflection phase 1b). *)
  let verdicts =
    List.map
      (fun f ->
        Printf.printf "reflection parity: %s\n%!" f;
        let out = Filename.temp_file "forge_parity" ".out" in
        let code =
          Sys.command (Printf.sprintf "%smarch --check --reflect-parity %s >%s 2>&1"
                         lib_path_env (Filename.quote f) (Filename.quote out)) in
        let text = try In_channel.with_open_bin out In_channel.input_all with Sys_error _ -> "" in
        (try Sys.remove out with Sys_error _ -> ());
        let lines = String.split_on_char '\n' text in
        List.iter (fun l -> if String.starts_with ~prefix:"parity" l then print_endline l) lines;
        let red = List.exists (fun l -> String.starts_with ~prefix:"parity: RED" l) lines in
        let nothing = List.exists (fun l -> String.starts_with ~prefix:"parity: NOTHING COMPARED" l) lines in
        if code = 0 then (f, if nothing then `Nothing else `Ok)
        else if red then (f, `Red)
        else begin
          (* the check's own diagnostics, so the failure is legible *)
          List.iter (fun l -> if not (String.starts_with ~prefix:"parity" l) then prerr_endline l) lines;
          (f, `Check_failed)
        end)
      files
  in
  let pick k = List.filter_map (fun (f, v) -> if v = k then Some f else None) verdicts in
  match pick `Red, pick `Check_failed with
  | [], [] when files <> [] && List.for_all (fun (_, v) -> v = `Nothing) verdicts ->
    (* Review round 2: the flag asked for evidence and no file gave any (no
       reflected function the net could run). A failure, not parity RED. *)
    Error
      (Printf.sprintf
         "reflection parity compared nothing: no input of any reflected function was compared in %s"
         (String.concat ", " files))
  | [], [] -> Ok ()
  | red, failed ->
    Error
      (String.concat "; "
         ((if red = [] then [] else [ Printf.sprintf "reflection parity RED in %s" (String.concat ", " red) ])
         @
         if failed = [] then []
         else
           [ Printf.sprintf "reflection parity: the check failed (no parity verdict) in %s"
               (String.concat ", " failed) ]))

(** Lemma tests (specs/todos/2026-11-02-lemma-uses-beyond-refinement.md ideas
    1 and 2), run by every `forge test` after the tests pass.  Each project
    source that declares a `@[lemma]` is checked with
    `march --check --lemma-test`: an unproved lemma's theorem is evaluated on
    generated inputs (a counterexample fails the run; otherwise it is
    "tested, not proved"), and an admitted one's in the interpreter and a
    compiled program (false in either fails the run: a compiler or runtime
    bug).  The `lemma-test` lines are printed per file.  A file with no lemma
    costs nothing. *)
let declares_lemma f =
  match In_channel.with_open_bin f In_channel.input_all with
  | text -> List.exists (fun l -> String.trim l = "@[lemma]") (String.split_on_char '\n' text)
  | exception Sys_error _ -> false

let run_lemma_tests ~lib_path_env (files : string list) : (unit, string) result =
  let verdicts =
    List.filter_map
      (fun f ->
        if not (declares_lemma f) then None
        else begin
          Printf.printf "lemma tests: %s\n%!" f;
          let out = Filename.temp_file "forge_lemma" ".out" in
          let code =
            Sys.command (Printf.sprintf "%smarch --check --lemma-test %s >%s 2>&1"
                           lib_path_env (Filename.quote f) (Filename.quote out)) in
          let text = try In_channel.with_open_bin out In_channel.input_all with Sys_error _ -> "" in
          (try Sys.remove out with Sys_error _ -> ());
          let lines = String.split_on_char '\n' text in
          List.iter (fun l -> if String.starts_with ~prefix:"lemma-test" l then print_endline l) lines;
          if code = 0 then Some (f, `Ok)
          else if List.exists (fun l -> String.starts_with ~prefix:"lemma-test: RED" l) lines then Some (f, `Red)
          else begin
            List.iter (fun l -> if not (String.starts_with ~prefix:"lemma-test" l) then prerr_endline l) lines;
            Some (f, `Check_failed)
          end
        end)
      files
  in
  let pick k = List.filter_map (fun (f, v) -> if v = k then Some f else None) verdicts in
  match pick `Red, pick `Check_failed with
  | [], [] -> Ok ()
  | red, failed ->
    Error
      (String.concat "; "
         ((if red = [] then [] else [ Printf.sprintf "lemma tests RED in %s" (String.concat ", " red) ])
         @
         if failed = [] then []
         else [ Printf.sprintf "lemma tests: the check failed in %s" (String.concat ", " failed) ]))

let preprocess proj =
  let gen_dir = Filename.concat proj.Project.root ".forge/generated" in
  let src_dir = Filename.concat proj.Project.root "src" in
  let lib_dir = Filename.concat proj.Project.root "lib" in
  let _ = Cmd_build.run_preprocessors ~proj ~src_dir ~gen_dir in
  let _ = Cmd_build.run_preprocessors ~proj ~src_dir:lib_dir ~gen_dir in
  ()

let test_scope proj = proj.Project.deps @ proj.Project.dev_deps @ proj.Project.test_deps

(** What comes before the tests of a project are compiled: the preprocessors,
    the dependency preflight and the FFI step (which may run cargo).  Gives
    the compiler flags of the [[ffi]] shims, the same ones `forge build` uses:
    without them a test that calls into native code fails to link, or to find
    its symbol in the interpreter. *)
let prepare_project proj =
  preprocess proj;
  let scope = test_scope proj in
  match Cmd_build.deps_preflight ~scope proj with
  | Error e -> Error e
  | Ok () -> Cmd_build.ffi_flags_full ~scope proj

(** Run forge test for a given list of test files (after directory expansion). *)
let run_files ?(verbose=false) ?(filter="") ?(coverage=false) ?(seed="") ?(skip_properties=false) ?(release=false) ?(reflection_parity=false) test_files =
  (* coverage is only supported on the interpreter path *)
  let use_interp = coverage || Sys.getenv_opt "MARCH_TEST_INTERPRETER" = Some "1" in
  match Project.load_optional () with
  | Error _ as e -> e
  | Ok None ->
    (* No project: fall back to interpreter for ad-hoc files. *)
    invoke_march_interp ~verbose ~filter ~coverage ~seed ~skip_properties ~lib_path_env:"" test_files
  | Ok (Some proj) ->
    match prepare_project proj with
    | Error e -> Error e
    | Ok ffi_flags ->
    let (lib_path_env, output, all_lib_paths, env_pfx) = project_env proj in
    let with_parity r =
      match r with
      | Ok () when reflection_parity ->
        run_reflection_parity ~lib_path_env (project_sources proj.Project.root)
      | r -> r
    in
    let with_lemmas r =
      match r with
      | Ok () -> run_lemma_tests ~lib_path_env (project_sources proj.Project.root)
      | r -> r
    in
    with_lemmas @@ with_parity @@
    if use_interp then
      invoke_march_interp ~verbose ~filter ~coverage ~seed ~skip_properties ~ffi_flags ~lib_path_env test_files
    else begin
      (* Compiled path: we need a single entry point.  When multiple test files
         are present, use the first one as entry — MARCH_LIB_PATH includes the
         test dir so all test files are resolved as imports.
         For multi-file test suites, the convention is that test files live in
         test/ and the compiler auto-discovers them via MARCH_LIB_PATH. *)
      let full_test_dir = Filename.concat proj.Project.root "test" in
      (* Named files that are only part of the suite: compile and run just
         those (plus test/'s helpers), not every test module test/ holds. *)
      let staged =
        stage_selected_tests ~test_dir:full_test_dir
          ~stage_dir:(Filename.concat proj.Project.root ".march/build/test-selected")
          test_files in
      let test_dir = match staged with
        | Some _ -> Filename.concat proj.Project.root ".march/build/test-selected"
        | None -> full_test_dir in
      let lib_path_with_test =
        if Sys.file_exists test_dir
        then Printf.sprintf "%sMARCH_LIB_PATH=%s:%s "
               (* lib/ must come BEFORE test/: MARCH_LIB_PATH order drives the
                  module check order, and test modules call into lib modules
                  (never the reverse).  With test/ first, a lib function still
                  bound to its pass-1 Mono placeholder gets pinned by the
                  first test call site, and every other call site with a
                  different record shape then fails to unify.
                  Use the full computed path (deps + every lib/ subdirectory)
                  so modules grouped into subfolders resolve. *)
               env_pfx
               (quoted_paths all_lib_paths)
               (Filename.quote test_dir)
        else lib_path_env
      in
      (* Use first test file as entry; MARCH_LIB_PATH provides the rest. *)
      let entry = match staged with Some e -> e | None -> List.hd test_files in
      invoke_compiled ~verbose ~filter ~seed ~skip_properties ~release ~ffi_flags ~lib_path_env:lib_path_with_test ~output entry
    end

let run_here ?(verbose=false) ?(filter="") ?(coverage=false) ?(seed="") ?(skip_properties=false) ?(release=false) ?(reflection_parity=false) ?(files=[]) () =
  if files <> [] then begin
    let expanded = expand_paths files in
    if expanded = [] then begin
      Printf.printf "no test files found\n%!";
      Ok ()
    end else
      run_files ~verbose ~filter ~coverage ~seed ~skip_properties ~release ~reflection_parity expanded
  end else
    match find_test_dir () with
    | Error _ as e -> e
    | Ok None ->
      Error "no test/ directory found (no forge.toml and no ./test/ directory)"
    | Ok (Some test_dir) ->
      if not (Sys.file_exists test_dir) then
        Error (Printf.sprintf "no test/ directory found at %s" test_dir)
      else begin
        let test_files = find_test_files test_dir in
        if test_files = [] then begin
          Printf.printf "no test files found under %s\n%!" test_dir;
          Ok ()
        end else
          run_files ~verbose ~filter ~coverage ~seed ~skip_properties ~release ~reflection_parity test_files
      end

(** forge's part of a run the March program finishes (forge/march/cmd_test.march):
    [prepare_project], when there is a project and a test file to run.  The
    program finds the tests again, and reports what stops it before that. *)
let prepare ~files () =
  let found =
    if files <> [] then expand_paths files <> []
    else
      match find_test_dir () with
      | Ok (Some dir) -> Sys.file_exists dir && find_test_files dir <> []
      | Ok None | Error _ -> false
  in
  if not found then Ok (March_program.Checked, "")
  else
    match Project.load_optional () with
    | Error _ | Ok None -> Ok (March_program.Checked, "")
    | Ok (Some proj) ->
      preprocess proj;
      Cmd_build.before_handover ~scope:(test_scope proj) proj

(** [affected]: `--affected` ([Some explain]), which runs the tests that a
    change can reach.  The choice and the record of the last run are the March
    program's (forge/march/affected.march); without that program there is
    nothing to choose with, so every test runs. *)
let run ?(verbose=false) ?(filter="") ?(coverage=false) ?(seed="") ?(skip_properties=false) ?(release=false) ?(reflection_parity=false) ?affected ?(files=[]) () =
  let no what = Error (Printf.sprintf "--affected cannot be combined with %s" what) in
  if affected <> None && files <> [] then no "test files: it chooses among all of the project's tests"
  else if affected <> None && coverage then no "--coverage"
  else if affected <> None
       && (skip_properties || Sys.getenv_opt "MARCH_SKIP_PROPERTIES" = Some "1")
  then no "skipped properties: a skipped property would be recorded as passed"
  else if affected <> None && Sys.getenv_opt "MARCH_TEST_INTERPRETER" = Some "1"
  then no "MARCH_TEST_INTERPRETER=1"
  else
  let here () =
    if affected <> None then
      prerr_endline "warning: this forge has no forge-march beside it, so --affected runs every test";
    run_here ~verbose ~filter ~coverage ~seed ~skip_properties ~release ~reflection_parity ~files () in
  match March_program.locate () with
  | None -> here ()
  | Some _ ->
    match prepare ~files () with
    | Error e -> Error e
    | Ok (deps, ffi_flags) ->
      let flag on name = if on then [ name ] else [] in
      let value v name = if v = "" then [] else [ name; v ] in
      match
        March_program.run_result ~deps
          ([ "test" ] @ flag verbose "--verbose" @ flag coverage "--coverage"
           @ flag skip_properties "--skip-properties" @ flag release "--release"
           @ flag reflection_parity "--reflection-parity"
           @ flag (affected <> None) "--affected" @ flag (affected = Some true) "--explain"
           @ value filter "--filter" @ value seed "--seed" @ value ffi_flags "--flags"
           @ List.concat_map (fun f -> [ "--file"; f ]) files)
      with
      | Some r -> r
      | None -> here ()
