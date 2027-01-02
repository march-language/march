(** forge — the March package manager and build tool *)

open Cmdliner
open March_forge

let handle = function
  | Ok ()   -> ()
  | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1

(* Same contract as [handle] for commands whose success carries a summary line. *)
let handle_msg = function
  | Ok msg  -> Printf.printf "%s\n%!" msg
  | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1

let known_builtin_names =
  [ "new"; "init"; "build"; "check"; "run"; "compile"; "test"; "lint"; "refactor"; "format";
    "refine"; "interactive"; "i"; "clean"; "deps"; "add"; "publish"; "retire"; "login"; "logout";
    "install"; "uninstall"; "archives"; "update"; "verify";
    "toolchain"; "upgrade"; "watch"; "bench"; "version"; "release";
    "licenses"; "tree"; "outdated"; "why"; "search"; "notebook"; "doc"; "phases"; "cap"; "audit"; "ffi"; "fix"; "help";
    "completions"; "deploy"; "hot-reload"; "topology"; "cluster"; "host"; "observe"; "diagnose"; "top"; "status"; "query"; "facts"; "impact" ]

(* --------------------------------------------------------- pre-dispatch ---
   Archive tasks look like "bastion.new" — dotted namespaces not used by any
   built-in command.  We intercept these before cmdliner so unknown commands
   route to installed archives rather than producing a usage error. ---------- *)

let print_archive_help name =
  let entries = Archive_store.load_registry () in
  match List.assoc_opt name entries with
  | None ->
    Printf.eprintf "error: '%s' is not an installed archive\n%!" name;
    Printf.eprintf "hint:  forge install %s  to install it\n%!" name;
    exit 1
  | Some entry ->
    let archive_root = match entry.Archive_store.source with
      | Archive_store.Path p -> p
      | _ -> Archive_store.archive_dir name
    in
    let source_str = match entry.Archive_store.source with
      | Archive_store.Registry { version } -> Printf.sprintf "registry (%s)" version
      | Archive_store.Git { url; git_ref; rev } ->
        let ref_str = match git_ref with Some r -> r | None -> "default" in
        let rev_str = match rev with
          | Some r -> Printf.sprintf " @%s" (String.sub r 0 (min 8 (String.length r)))
          | None -> ""
        in
        Printf.sprintf "git %s (%s%s)" url ref_str rev_str
      | Archive_store.Path p -> Printf.sprintf "path %s" p
    in
    Printf.printf "Archive: %s\n" name;
    Printf.printf "Source:  %s\n" source_str;
    let tasks = Archive_store.list_archive_tasks archive_root in
    if tasks = [] then
      Printf.printf "Tasks:   (none declared)\n%!"
    else begin
      Printf.printf "Tasks:\n%!";
      List.iter (fun (cmd, _, _) ->
          Printf.printf "  forge %-30s\n%!" cmd
        ) tasks
    end

(* ------------------------------------------------------------- --offline ---
   A GLOBAL flag, accepted anywhere before a bare `--` and by every command
   (`forge --offline build`, `forge build --offline`, `forge deps --offline`).
   It is taken out of argv here, before cmdliner or any pre-dispatch sees it,
   and recorded in Net_gate — the one module that decides whether forge may
   touch the network. Exporting FORGE_OFFLINE=1 as well makes archive tasks
   and external `forge-<cmd>` subcommands inherit it. *)
let argv =
  let (offline, argv) = Net_gate.extract_flag Sys.argv in
  if offline then begin
    Net_gate.set_offline true;
    Unix.putenv Net_gate.env_var "1"
  end;
  argv

(* Not a command for people: forge-march asks for the registry client. *)
let () =
  match Array.to_list argv with
  | _ :: flag :: file :: rest when flag = March_program.client_flag ->
    March_program.write_client ~file ~quiet:(rest = [ "--quiet" ]);
    exit 0
  | _ -> ()

let () =
  if Array.length argv >= 2 then begin
    let cmd = argv.(1) in
    (* "forge help <archive>" — show tasks for a named archive *)
    if cmd = "help" && Array.length argv >= 3 then begin
      let topic = argv.(2) in
      let entries = Archive_store.load_registry () in
      if List.mem_assoc topic entries then begin
        print_archive_help topic;
        exit 0
      end
      (* else fall through to cmdliner's built-in help *)
    end;
    (* Intercept dotted namespace commands like "bastion.new" *)
    if String.length cmd > 0 && cmd.[0] <> '-' && String.contains cmd '.' then begin
      let args =
        if Array.length argv > 2 then
          Array.to_list (Array.sub argv 2 (Array.length argv - 2))
        else []
      in
      (* A task that asks for it runs as a compiled program (Task_program),
         which the March program has no code for.  It cannot say so: its exit
         status is the task's own.  So forge looks first; the March program
         reports a file that cannot be read. *)
      let compiled =
        match Archive_store.find_task cmd with
        | Some t -> t.Archive_store.compile
        | None | exception _ -> false
      in
      if not compiled then
        (match March_program.run ([ "task"; cmd; "--" ] @ args) with Some status -> exit status | None -> ());
      (match Archive_store.find_task cmd with
       | exception Toml.Parse_error m -> Printf.eprintf "error: TOML parse error, %s\n%!" m; exit 1
       | Some { Archive_store.task_file; lib_paths; compile } ->
         exit (Archive_store.run_task ~compile task_file lib_paths args)
       | None ->
         let ns = String.sub cmd 0 (String.index cmd '.') in
         Printf.eprintf "error: unknown command '%s'\n%!" cmd;
         Printf.eprintf "hint:  install the %s archive with: forge install %s\n%!" ns ns;
         exit 1)
    end;
    (* Intercept external forge-<cmd> binaries on PATH *)
    if cmd.[0] <> '-' then begin
      let path_lookup name =
        let path = try Sys.getenv "PATH" with Not_found -> "" in
        let dirs = String.split_on_char ':' path in
        List.find_map (fun dir ->
            let full = Filename.concat dir name in
            if Sys.file_exists full then Some full else None
          ) dirs
      in
      match Cli_ext.external_subcommand
              ~known:known_builtin_names ~argv1:cmd ~path_lookup with
      | Some exe ->
        let rest = Array.sub argv 2 (max 0 (Array.length argv - 2)) in
        let argv = Array.append [| exe |] rest in
        Unix.execv exe argv
      | None -> ()
    end
  end

(* ------------------------------------------------------------------ forge new *)

let new_cmd =
  let name =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"NAME" ~doc:"Project name")
  in
  let app_flag  = Arg.(value & flag & info ["app"]  ~doc:"Application project (default)") in
  let lib_flag  = Arg.(value & flag & info ["lib"]  ~doc:"Library project") in
  let tool_flag = Arg.(value & flag & info ["tool"] ~doc:"CLI tool project") in
  let run name _is_app is_lib is_tool =
    let pt =
      if is_lib  then Project.Lib
      else if is_tool then Project.Tool
      else Project.App
    in
    (* Moved to March: see forge/lib/march_program.ml.  forge finds the
       syntax reference (it sits next to the stdlib of forge's own install)
       and names it to the program. *)
    let kind = match pt with Project.Lib -> [ "--lib" ] | Project.Tool -> [ "--tool" ] | Project.App -> [] in
    let reference = match Scaffold.find_syntax_reference () with Some f -> [ "--syntax-reference"; f ] | None -> [] in
    March_program.run_or ("new" :: kind @ reference @ [ "--"; name ]) (fun () ->
        match Scaffold.scaffold name pt with
        | Ok () ->
          Printf.printf "created %s project '%s'\n%!"
            (Project.project_type_to_string pt) name
        | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1)
  in
  Cmd.v (Cmd.info "new" ~doc:"Create a new March project")
    Term.(const run $ name $ app_flag $ lib_flag $ tool_flag)

(* ----------------------------------------------------------------- forge build *)

let workspace_package_flag =
  Arg.(value & opt (some string) None &
       info ["p"; "package"] ~docv:"NAME"
         ~doc:"In a workspace, build only the member named NAME.")

let build_cmd =
  let release =
    Arg.(value & flag & info ["release"] ~doc:"Build in release mode")
  in
  let dump_phases =
    Arg.(value & flag & info ["dump-phases"]
           ~doc:"Serialize each compiler IR stage to march-phases/phases.json")
  in
  let frozen =
    Arg.(value & flag & info ["frozen"; "locked"]
           ~doc:"Fail (don't re-resolve) if forge.lock is out of date with forge.toml.")
  in
  let target =
    Arg.(value & opt (some string) None &
         info ["target"] ~docv:"TARGET"
           ~doc:"Compilation target: native (default), linux/amd64, linux/arm64, js, \
                 wasm32-unknown-unknown, wasm64-wasi, wasm32-wasi. The $(b,linux/*) targets \
                 cross-compile a dynamic-glibc Linux binary via $(b,zig cc). \
                 Use $(b,js) to emit an ES module (.mjs) for browsers and Node.js.")
  in
  let hot_reload =
    Arg.(value & flag & info ["hot-reload"]
           ~doc:"Make a debug build hot-reloadable, as a $(b,--release) build of a project with a \
                 $(b,[hot-reload]) section always is. A plain dev build is not, and \
                 $(b,forge deploy hot) cannot patch it.")
  in
  let wasm_tracing_heap =
    Arg.(value & flag & info ["wasm-tracing-heap"]
           ~doc:"Use the host-driven tracing heap with $(b,--target wasm32-unknown-unknown).")
  in
  (* D26: after a successful build of a topology app, warn about each pool
     whose derived caps widen relative to a recorded deploy. *)
  let report binary =
    (match Project.load () with
     | Ok proj -> List.iter prerr_endline (Pool_caps.build_warnings ~proj ())
     | Error _ -> ());
    Printf.printf "built: %s\n%!" binary
  in
  let run r hr d f pkg tgt tracing_heap =
    if tracing_heap && not (Cmd_build.is_browser_target tgt) then begin
      prerr_endline "error: --wasm-tracing-heap requires --target wasm32-unknown-unknown";
      exit 1
    end;
    let extra_flags = if tracing_heap then " --wasm-tracing-heap" else "" in
    let build () =
      match Project.load () with
      | Ok proj when hr && Cmd_build.hcr_of proj = None ->
        Error "--hot-reload needs an app with module_prefix and public_key in forge.toml's [hot-reload]"
      | _ ->
        Cmd_build.build ~release:r ~hot_reload:(r || hr) ~dump_phases:d ~frozen:f ?target:tgt ~extra_flags ()
    in
    let cwd = Sys.getcwd () in
    match Workspace.find_root cwd with
    | Some root when root = cwd ->
      let members = Workspace.members_from_root root in
      if members <> [] then
        (match Workspace.run_for_members ~root ~members ~package:pkg
                 (fun () ->
                    match build () with
                    | Ok binary -> report binary; Ok ()
                    | Error m   -> Error m) with
         | Ok ()   -> ()
         | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1)
      else begin
        match build () with
        | Ok binary -> report binary
        | Error m   -> Printf.eprintf "error: %s\n%!" m; exit 1
      end
    | _ ->
      match build () with
      | Ok binary -> report binary
      | Error m   -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "build" ~doc:"Build the current project")
    Term.(const run $ release $ hot_reload $ dump_phases $ frozen $ workspace_package_flag $ target $ wasm_tracing_heap)

(* ----------------------------------------------------------------- forge check *)

let check_cmd =
  let ocaml () =
    match Cmd_check.check () with
    | Ok msg  -> Printf.printf "%s\n%!" msg
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  let run () =
    match Cmd_check.through_program () with
    | None -> ocaml ()
    | Some 0 -> ()
    | Some status -> exit status
  in
  Cmd.v (Cmd.info "check"
           ~doc:"Typecheck every .march file in the project without producing a binary, and run the \
                 project's own rules (rules.dl) if it has them")
    Term.(const run $ const ())

(* ------------------------------------------------------------------- forge fix *)

let fix_cmd =
  let dry =
    Arg.(value & flag & info ["dry-run"; "n"]
           ~doc:"Show what would change without writing any files") in
  let contracts =
    Arg.(value & flag & info ["contracts"]
           ~doc:"Insert @[no_alloc] on functions the compiler verified allocation-free.                  Default scope: functions whose compiled form reuses memory in place or                  stack-allocates; widen it with `[contracts] no_alloc = [...]` globs in forge.toml") in
  let paths =
    Arg.(value & pos_all string [] & info [] ~docv:"PATH"
           ~doc:"Fix the .march files under these files or directories instead of the \
                 current project (no forge.toml needed). Repeats until no fix applies. \
                 MARCH_BIN names the compiler to ask; default `march` on PATH.") in
  let only =
    Arg.(value & opt (list string) [] & info ["only"] ~docv:"CODE[,CODE]"
           ~doc:"Apply only the fixes of diagnostics with these codes \
                 (e.g. `cap_result_unhandled,stdlib_internal`). Naming a code also applies \
                 its fixes that are only a guess, which plain `forge fix` never does: \
                 `--only migrate_rename_suggested` adds the migrate clause the compiler \
                 proposes for a state field that looks renamed.") in
  let run d c only paths =
    let report = function
      | Ok msg  -> Printf.printf "%s\n%!" msg
      | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
    in
    if paths = [] && only <> [] && c then report (Error "--only does not combine with --contracts")
    else if paths <> [] && c then report (Error "--contracts works on a project, not on paths")
    else
      March_program.run_or (Cmd_fix.program_args ~dry_run:d ~contracts:c ~only paths) (fun () ->
          report
            (if paths = [] then Cmd_fix.run ~dry_run:d ~contracts:c ~only ()
             else Cmd_fix.run_paths ~dry_run:d ~only paths))
  in
  Cmd.v (Cmd.info "fix"
           ~doc:"Apply safe auto-fixes for compiler diagnostics (missing needs, unused params, redundant arms)")
    Term.(const run $ dry $ contracts $ only $ paths)

(* ------------------------------------------------------------------- forge run *)

let run_cmd =
  let dump_phases =
    Arg.(value & flag & info ["dump-phases"]
           ~doc:"Serialize each compiler IR stage to march-phases/phases.json")
  in
  let compiled =
    Arg.(value & flag & info ["compiled"]
           ~doc:"Compile via the LLVM pipeline first, then execute the resulting binary")
  in
  let target =
    Arg.(value & opt (some string) None &
         info ["target"] ~docv:"TARGET"
           ~doc:"Compilation target when using $(b,--compiled): native (default) or js. \
                 With $(b,js), builds an .mjs module then runs it with node.")
  in
  let files =
    Arg.(value & pos_all string [] &
         info [] ~docv:"FILE"
           ~doc:"A single .march file to run, followed by any arguments for the \
                 program itself (separate them with $(b,--)). Omit FILE to run \
                 the project's entry point. A file named here still sees the \
                 surrounding project's modules and FFI shims when there is one.")
  in
  let processes =
    Arg.(value & flag & info ["processes"]
           ~doc:"For a topology app: one process per pool (per host listed for it in \
                 the $(b,--env) overlay), each a node of one local cluster, instead of \
                 every pool in one process. Ctrl-C drains and stops them all.")
  in
  let fail_fast =
    Arg.(value & flag & info ["fail-fast"]
           ~doc:"With $(b,--processes): stop every process as soon as one exits.")
  in
  let run_env =
    Arg.(value & opt (some string) None & info ["env"] ~docv:"ENV"
           ~doc:"For a topology app: apply the topology.$(docv).toml overlay (host labels).")
  in
  let run_hot_reload =
    Arg.(value & flag & info ["hot-reload"]
           ~doc:"With $(b,--processes): build with hot reload and give every process a \
                 reload socket under .forge/run/, so $(b,forge topology status) reports \
                 its code versions and epoch pins.")
  in
  let run_grant =
    Arg.(value & opt (some string) None & info ["grant"] ~docv:"SCOPES"
           ~doc:"Narrow the program's launch authority to $(docv), a scope list such as \
                 $(b,'IO.Console, IO.FileRead(\"/srv/\")'), by setting $(b,MARCH_GRANT) for \
                 the run. It must lie within what $(b,main) requests; otherwise the \
                 program exits with status 2 before it starts.")
  in
  let run d c tgt fs p ff e hr g =
    (* The first positional is always the FILE; everything after it belongs to
       the program.  There is deliberately no spelling that passes arguments to
       the PROJECT entry: cmdliner records the positionals but not where `--`
       sat, so `forge run -- a b` cannot be told apart from a file `a` with one
       argument, and guessing (e.g. "it's a file if it exists") is worse than
       not offering it. *)
    let (file, args) = match fs with
      | []          -> (None, [])
      | f :: rest   -> (Some f, rest)
    in
    handle (Cmd_run.run ~dump_phases:d ~compiled:c ?target:tgt ?file ~args ~processes:p ~fail_fast:ff
              ~hot_reload:hr ?env:e ?grant:g ())
  in
  Cmd.v (Cmd.info "run" ~doc:"Build and run the current project, or a single file")
    Term.(const run $ dump_phases $ compiled $ target $ files $ processes $ fail_fast $ run_env $ run_hot_reload $ run_grant)

(* ------------------------------------------------------------------ forge test *)

let test_cmd =
  let verbose =
    Arg.(value & flag & info ["v"; "verbose"] ~doc:"Show each test name as it runs")
  in
  let coverage =
    Arg.(value & flag & info ["coverage"] ~doc:"Collect and report test coverage")
  in
  let filter =
    Arg.(value & opt string "" &
         info ["filter"] ~docv:"PATTERN" ~doc:"Only run tests whose name matches PATTERN")
  in
  let seed =
    Arg.(value & opt string "" &
         info ["seed"] ~docv:"SEED" ~doc:"Deterministic seed for property tests (see stdlib/check.march)")
  in
  let skip_props =
    Arg.(value & flag & info ["skip-properties"] ~doc:"Skip property-based tests (Check.all)")
  in
  let release =
    Arg.(value & flag & info ["release"]
           ~doc:"Compile test binary with -O2 instead of the default -O0 (slower build, faster test runtime)")
  in
  let reflection_parity =
    Arg.(value & flag & info ["reflection-parity"]
           ~doc:"After the tests pass, compare every reflected function's logic definition with the \
                 interpreter on generated inputs, boundary Ints included (refinement reflection's \
                 parity net); fail on a mismatch or an interpreter failure")
  in
  let affected =
    Arg.(value & flag & info ["affected"]
           ~doc:"Run only the tests that a change since their last passing run can reach. Tests that \
                 read a file, the network or the environment always run")
  in
  let explain =
    Arg.(value & flag & info ["explain"] ~doc:"With --affected: say why each test runs")
  in
  let files =
    Arg.(value & pos_all string [] &
         info [] ~docv:"FILE" ~doc:"Test files to run (default: all test files under test/)")
  in
  let upgrade_from =
    Arg.(value & opt (some string) None &
         info ["upgrade-from"] ~docv:"REF"
           ~doc:"Upgrade test for a topology app: check out $(docv) (a git ref) under \
                 .forge/upgrade/, build and start it as local processes with reload \
                 sockets, run each test/upgrade_*.march against it, hot-deploy the working \
                 tree into the running processes, wait for the drains, and fail if the \
                 test's own checks fail or the reload servers report dropped messages, \
                 hard-deadline kills or lost markers. Runs instead of the unit tests.")
  in
  let run v c f s sp r rp aff expl fs pkg up =
    if expl && not aff then begin
      prerr_endline "error: --explain needs --affected"; exit 1
    end;
    let affected = if aff then Some expl else None in
    match up with
    | Some ref_ ->
      (match Upgrade_test.run ~ref_ () with
       | Ok summary -> print_endline summary
       | Error m -> Printf.eprintf "%s\n%!" m; exit 1)
    | None ->
    let cwd = Sys.getcwd () in
    match Workspace.find_root cwd with
    | Some root when root = cwd ->
      let members = Workspace.members_from_root root in
      if members <> [] then
        handle (Workspace.run_for_members ~root ~members ~package:pkg
                  (fun () -> Cmd_test.run ~verbose:v ~coverage:c ~filter:f ~seed:s ~skip_properties:sp ~release:r ~reflection_parity:rp ?affected ~files:fs ()))
      else
        handle (Cmd_test.run ~verbose:v ~coverage:c ~filter:f ~seed:s ~skip_properties:sp ~release:r ~reflection_parity:rp ?affected ~files:fs ())
    | _ ->
      handle (Cmd_test.run ~verbose:v ~coverage:c ~filter:f ~seed:s ~skip_properties:sp ~release:r ~reflection_parity:rp ?affected ~files:fs ())
  in
  Cmd.v (Cmd.info "test" ~doc:"Run the test suite")
    Term.(const run $ verbose $ coverage $ filter $ seed $ skip_props $ release $ reflection_parity $ affected $ explain $ files $ workspace_package_flag $ upgrade_from)

(* ------------------------------------------------------------------ forge lint *)

let lint_cmd =
  let strict =
    Arg.(value & flag &
         info ["strict"] ~doc:"Treat warnings as errors; exit 1 on any warning or error")
  in
  let all =
    Arg.(value & flag &
         info ["all"] ~doc:"Also report hint-severity findings (off by default)")
  in
  let run s a pkg =
    let cwd = Sys.getcwd () in
    match Workspace.find_root cwd with
    | Some root when root = cwd ->
      let members = Workspace.members_from_root root in
      if members <> [] then
        handle (Workspace.run_for_members ~root ~members ~package:pkg
                  (fun () -> Cmd_lint.run ~strict:s ~all:a ()))
      else
        handle (Cmd_lint.run ~strict:s ~all:a ())
    | _ ->
      handle (Cmd_lint.run ~strict:s ~all:a ())
  in
  Cmd.v (Cmd.info "lint" ~doc:"Run the coding-standard rule checker")
    Term.(const run $ strict $ all $ workspace_package_flag)

(* ---------------------------------------------------------------- forge refine *)

let refine_cmd =
  let target =
    Arg.(value & pos 0 string "" & info [] ~docv:"FN"
           ~doc:"Function to refine; a bare or qualified name (Module.fn)") in
  let all =
    Arg.(value & flag & info ["all"]
           ~doc:"Sweep every function in the project instead of one named function") in
  let apply =
    Arg.(value & flag & info ["apply"]
           ~doc:"Write the proposed annotations into the source (default: print only)") in
  let budget =
    Arg.(value & opt int Cmd_refine.default_budget &
         info ["budget"] ~docv:"N"
           ~doc:"Cap the hypothesis re-checks the inference may spend per function") in
  let fixpoint =
    Arg.(value & flag & info ["fixpoint"]
           ~doc:"With --apply, repeat until a round applies nothing. A contract only \
                 becomes visible to a caller once the callee carries it, so each round \
                 propagates one call hop.") in
  let postconditions =
    Arg.(value & flag & info ["postconditions"]
           ~doc:"Propose RETURN refinements instead: the contract that lets a \
                 function's CALLERS discharge their obligations. Preconditions \
                 propagate up the call graph; postconditions propagate down.") in
  let infer =
    Arg.(value & flag & info ["infer"]
           ~doc:"Propose every refinement the checker can verify, module-wide (march --refine-infer), \
                 and an @[decreases(...)] metric for recursion it cannot show to terminate; \
                 with --apply, write them and re-check") in
  let diff =
    Arg.(value & flag & info ["diff"] ~doc:"With --infer: print the edits as a diff without writing") in
  let apply_public =
    Arg.(value & flag & info ["apply-public"]
           ~doc:"With --infer --apply: also write preconditions on public functions with no \
                 caller in the project (a library's API; its callers are elsewhere)") in
  let allow_caller_violations =
    Arg.(value & flag & info ["allow-caller-violations"]
           ~doc:"With --infer: accept a precondition that turns an existing caller into a \
                 violation (the caller is then yours to fix)") in
  let run t a ap fx po b inf df apub acv =
    if inf || fx then
      handle_msg
        (Cmd_refine.run ~infer:inf ~diff:df ~apply:ap ~fixpoint:fx ~apply_public:apub
           ~allow_caller_violations:acv ~target:t ())
    else begin
      if t = "" && not a then begin
        Printf.eprintf "error: forge refine needs a function name, or --all\n%!";
        exit 1
      end;
      handle_msg (Cmd_refine.run ~all:a ~apply:ap ~fixpoint:fx ~postconditions:po ~budget:b ~target:t ())
    end
  in
  Cmd.v
    (Cmd.info "refine"
       ~doc:"Suggest a refinement type for a function's parameters"
       ~man:[ `S Manpage.s_description;
              `P "Proposes the parameter refinement that discharges the \
                  refinement obligations a function's body leaves unproven. \
                  A suggestion is only made when the checker itself proves the \
                  obligations under it, so `march check` after --apply agrees \
                  with what was printed." ])
    Term.(const run $ target $ all $ apply $ fixpoint $ postconditions $ budget $ infer $ diff $ apply_public $ allow_caller_violations)

(* -------------------------------------------------------------- forge refactor *)

let refactor_cmd =
  let dry =
    Arg.(value & flag &
         info ["dry-run"; "n"] ~doc:"Preview changes without writing any files") in
  let kind =
    Arg.(value & opt string "any" &
         info ["kind"] ~docv:"K"
           ~doc:"Restrict rename to one category: fn, type, ctor, module, field, var, or any") in
  let rename =
    let old_ = Arg.(required & pos 0 (some string) None & info [] ~docv:"OLD") in
    let new_ = Arg.(required & pos 1 (some string) None & info [] ~docv:"NEW") in
    let pat =
      Arg.(value & flag &
           info ["pattern"; "p"] ~doc:"Treat OLD as a regex; NEW may use \\1 backreferences") in
    let run o n k p d = handle (Cmd_refactor.rename ~old_name:o ~new_name:n ~kind:k ~pattern:p ~dry_run:d ()) in
    Cmd.v (Cmd.info "rename" ~doc:"Rename a symbol and all its references project-wide")
      Term.(const run $ old_ $ new_ $ kind $ pat $ dry)
  in
  let move =
    let decl = Arg.(required & pos 0 (some string) None & info [] ~docv:"DECL") in
    let dest = Arg.(required & pos 1 (some string) None & info [] ~docv:"DEST.march") in
    let run dc ds d = handle (Cmd_refactor.move ~decl:dc ~dest:ds ~dry_run:d ()) in
    Cmd.v (Cmd.info "move" ~doc:"Move a top-level declaration to another file")
      Term.(const run $ decl $ dest $ dry)
  in
  let replace =
    let p = Arg.(required & pos 0 (some string) None & info [] ~docv:"PATTERN") in
    let t = Arg.(required & pos 1 (some string) None & info [] ~docv:"TEMPLATE") in
    let run pp tt d = handle (Cmd_refactor.replace ~pat:pp ~tmpl:tt ~dry_run:d ()) in
    Cmd.v (Cmd.info "replace"
             ~doc:"Structural find-and-replace; PATTERN/TEMPLATE use \\$metavariables, e.g. 'f(\\$a, \\$b)' 'g(\\$b, \\$a)'")
      Term.(const run $ p $ t $ dry)
  in
  let fix =
    let run d = handle (Cmd_refactor.fix ~dry_run:d ()) in
    Cmd.v (Cmd.info "fix" ~doc:"Apply safe naming-convention fixes (snake_case functions) project-wide")
      Term.(const run $ dry)
  in
  let bundle =
    let fn = Arg.(required & pos 0 (some string) None & info [] ~docv:"FN") in
    let record =
      Arg.(value & opt string "" &
           info ["record"; "r"] ~docv:"NAME"
             ~doc:"Name for the generated record type (default: <Fn>Args)") in
    let run f r d = handle (Cmd_refactor.bundle ~fn_name:f ~record:r ~dry_run:d ()) in
    Cmd.v (Cmd.info "bundle"
             ~doc:"Introduce a parameter object: bundle FN's parameters into a generated record, rewriting the function and all call sites")
      Term.(const run $ fn $ record $ dry)
  in
  Cmd.group (Cmd.info "refactor" ~doc:"Project-wide, parser-based refactorings")
    [ rename; move; replace; fix; bundle ]

(* ---------------------------------------------------------------- forge format *)

let format_cmd =
  let check =
    Arg.(value & flag & info ["check"] ~doc:"Check formatting only, no writes")
  in
  let stdin =
    Arg.(value & flag & info ["stdin"] ~doc:"Read from stdin, write formatted output to stdout (for editor integration)")
  in
  let ocaml c s = handle (Cmd_format.run ~check:c ~stdin:s) in
  let run c s =
    if not s then March_program.run_or ("format" :: (if c then [ "--check" ] else [])) (fun () -> ocaml c false)
    else
      (* The March program cannot read all of standard input, so it gets the
         text in a file. *)
      match March_program.locate () with
      | None -> ocaml c true
      | Some _ ->
        set_binary_mode_in Stdlib.stdin true;
        let src = In_channel.input_all Stdlib.stdin in
        let tmp = Filename.temp_file "forge-format" ".march" in
        Out_channel.with_open_bin tmp (fun oc -> output_string oc src);
        let status = March_program.run [ "format"; "--stdin-file"; tmp ] in
        (try Sys.remove tmp with Sys_error _ -> ());
        (match status with Some 0 | None -> () | Some n -> exit n)
  in
  Cmd.v (Cmd.info "format" ~doc:"Format all .march source files")
    Term.(const run $ check $ stdin)

(* ---------------------------------------------------------- forge interactive *)

let interactive_cmd =
  Cmd.v (Cmd.info "interactive" ~doc:"Launch the March REPL with project context")
    Term.(const (fun () -> handle (Cmd_interactive.run ())) $ const ())

let i_cmd =
  Cmd.v (Cmd.info "i" ~doc:"Alias for 'interactive'")
    Term.(const (fun () -> handle (Cmd_interactive.run ())) $ const ())

(* ----------------------------------------------------------------- forge clean *)

let clean_cmd =
  let cas =
    Arg.(value & flag & info ["cas"] ~doc:"Also remove .march/cas/ and the object store ~/.march/cas/objects-v1/")
  in
  let all =
    Arg.(value & flag & info ["all"] ~doc:"Remove the entire .march/ directory and the object store ~/.march/cas/objects-v1/")
  in
  (* Moved to March: see forge/lib/march_program.ml. *)
  let run c a =
    March_program.run_or ("clean" :: (if c then [ "--cas" ] else []) @ (if a then [ "--all" ] else []))
      (fun () -> handle (Cmd_clean.run ~cas:c ~all:a))
  in
  Cmd.v (Cmd.info "clean" ~doc:"Remove build artifacts")
    Term.(const run $ cas $ all)

(* ------------------------------------------------------------------ forge deps *)

let deps_update_cmd =
  let name =
    Arg.(value & pos 0 (some string) None &
         info [] ~docv:"NAME" ~doc:"Dependency to update (omit to update all)")
  in
  let run n = handle (Cmd_deps.run_update n) in
  Cmd.v (Cmd.info "update" ~doc:"Update one or all dependencies")
    Term.(const run $ name)

let deps_cmd =
  let accept_caps =
    Arg.(value & flag & info ["accept-caps"]
           ~doc:"Keep a dependency change that asks for capabilities \
                 forge.caps.lock does not grant, and record the new set. \
                 Without it, such a change (a version edited in forge.toml, \
                 say) is refused and forge.lock is left as it was. Installing \
                 what forge.lock already says is never gated.")
  in
  let install_term =
    Term.(const (fun ac ->
        handle (Dep_change.deps ~accept:ac ()))
          $ accept_caps)
  in
  Cmd.group ~default:install_term
    (Cmd.info "deps" ~doc:"Install and manage project dependencies")
    [deps_update_cmd]

(* ------------------------------------------------------------------- forge add *)

let add_cmd =
  let name =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"NAME"
           ~doc:"Dependency name. From the registry, $(b,NAME) takes the newest stable release that fits what the \
                 project and its packages already ask of it; $(b,NAME@REQUIREMENT) (for example $(b,depot@1.4.2) or \
                 $(b,'depot@~> 1.4')) takes one of your choice")
  in
  let git =
    Arg.(value & opt (some string) None &
         info ["git"] ~docv:"URL" ~doc:"Git repository URL")
  in
  let tag =
    Arg.(value & opt (some string) None &
         info ["tag"] ~docv:"TAG" ~doc:"Git tag (e.g. v1.0)")
  in
  let branch =
    Arg.(value & opt (some string) None &
         info ["branch"] ~docv:"BRANCH" ~doc:"Git branch (default: main)")
  in
  let rev =
    Arg.(value & opt (some string) None &
         info ["rev"] ~docv:"REV" ~doc:"Git revision (exact commit)")
  in
  let path =
    Arg.(value & opt (some string) None &
         info ["path"] ~docv:"PATH" ~doc:"Local filesystem path")
  in
  let dev =
    Arg.(value & flag & info ["dev"] ~doc:"Add to [dev-deps] (dev + test)")
  in
  let dev_only =
    Arg.(value & flag & info ["dev-only"] ~doc:"Add to [dev-only-deps] (dev only, not test)")
  in
  let test_dep =
    Arg.(value & flag & info ["test"] ~doc:"Add to [test-deps] (test only, not dev)")
  in
  let force =
    Arg.(value & flag & info ["force"] ~doc:"Replace the dependency if it already exists. Its $(b,grant) stays")
  in
  let accept_caps =
    Arg.(value & flag & info ["accept-caps"]
           ~doc:"Keep the dependency even though it asks for capabilities \
                 forge.caps.lock does not grant it, and record its new set \
                 there. Without this flag such an add is refused and \
                 forge.toml and forge.lock are left unchanged.")
  in
  let run n g t b r p d do_ td f ac =
    handle (Dep_change.add ~accept_caps:ac ~name:n ~git:g ~tag:t ~branch:b ~rev:r ~path:p
              ~dev:d ~dev_only:do_ ~test_dep:td ~force:f ())
  in
  Cmd.v (Cmd.info "add" ~doc:"Add a dependency to forge.toml"
           ~man:[
             `S Manpage.s_description;
             `P "Adds the dependency to forge.toml and resolves it. When the \
                 project has a capability baseline (forge.caps.lock, from \
                 $(b,forge audit --record)), every dependency the add brings in \
                 or changes is then compared against it, in the mode the \
                 baseline was recorded in. One that asks for a capability it \
                 was not granted is refused: the delta is printed, forge.toml \
                 and forge.lock are restored, and the command exits non-zero. \
                 Re-run with $(b,--accept-caps) to keep it.";
           ])
    Term.(const run $ name $ git $ tag $ branch $ rev $ path $ dev $ dev_only $ test_dep $ force $ accept_caps)

(* ------------------------------------------------------------------ forge help *)

let help_cmd =
  let topic =
    Arg.(value & pos 0 (some string) None &
         info [] ~docv:"COMMAND" ~doc:"Command to show help for")
  in
  let run t =
    match t with
    | None ->
      (* Print installed archives after the standard help *)
      let entries = Archive_store.load_registry () in
      if entries <> [] then begin
        Printf.printf "\nInstalled archives (use 'forge help <name>' for task list):\n";
        List.iter (fun (name, entry) ->
            let root = match entry.Archive_store.source with
              | Archive_store.Path p -> p
              | _ -> Archive_store.archive_dir name
            in
            let tasks = Archive_store.list_archive_tasks root in
            let task_names = List.map (fun (cmd, _, _) -> cmd) tasks in
            Printf.printf "  %-12s  %s\n%!" name (String.concat ", " task_names)
          ) entries
      end;
      `Help (`Auto, None)
    | Some c -> `Help (`Auto, Some c)
  in
  Cmd.v (Cmd.info "help" ~doc:"Show help for forge or a specific command")
    Term.(ret (const run $ topic))

(* --------------------------------------------------------------- forge search *)

let search_cmd =
  let query =
    Arg.(value & pos 0 string "" &
         info [] ~docv:"QUERY" ~doc:"Name to search for (fuzzy/substring)")
  in
  let type_sig =
    Arg.(value & opt string "" &
         info ["type"; "t"] ~docv:"TYPE" ~doc:"Type signature to search for")
  in
  let doc_query =
    Arg.(value & opt string "" &
         info ["doc"; "d"] ~docv:"KEYWORDS" ~doc:"Keywords to search in doc strings")
  in
  let law_query =
    Arg.(value & opt string "" &
         info ["law"] ~docv:"TEXT"
           ~doc:"Search the theorems of @[lemma]s: TEXT appears in a theorem (case and spaces ignored), \
                 names a function a theorem calls, or is a shape such as `f(f(x)) == x` (a one-letter \
                 callee is any function, other names any term)")
  in
  let callers =
    Arg.(value & opt string "" &
         info ["callers"] ~docv:"NAME" ~doc:"Find call sites that reference NAME (reverse-reference search)")
  in
  let limit =
    Arg.(value & opt int 20 &
         info ["limit"; "n"] ~docv:"N" ~doc:"Maximum number of results (default 20)")
  in
  let as_json =
    Arg.(value & flag & info ["json"] ~doc:"Output results as JSON (for tooling)")
  in
  let plain =
    Arg.(value & flag & info ["plain"] ~doc:"Plain text output, no colors (for piping or LLM use)")
  in
  let rebuild =
    Arg.(value & flag & info ["rebuild"] ~doc:"Rebuild the search index before searching")
  in
  let run q t d l c n j p r =
    Cmd_search.run ~query:q ~type_sig:t ~doc_query:d ~law_query:l ~callers:c ~limit:n ~as_json:j ~plain:p ~rebuild:r ()
  in
  Cmd.v
    (Cmd.info "search"
       ~doc:"Search stdlib and dependencies for functions, types, and constructors")
    Term.(const run $ query $ type_sig $ doc_query $ law_query $ callers $ limit $ as_json $ plain $ rebuild)

(* --------------------------------------------------------------- forge publish *)

let publish_cmd =
  let old_source =
    Arg.(value & opt (some string) None &
         info ["old-source"] ~docv:"DIR"
           ~doc:"Path to the previous version's source tree for semver checking")
  in
  let dry_run =
    Arg.(value & flag & info ["dry-run"]
           ~doc:"Validate only; do not submit to registry")
  in
  let registry =
    Arg.(value & opt (some string) None &
         info ["registry"] ~docv:"URL"
           ~doc:"Registry base URL (default: $(b,FORGE_REGISTRY) env var, or https://forgepm.org)")
  in
  let insecure =
    Arg.(value & flag & info ["insecure"]
           ~doc:"Allow a http:// registry (local dev only)")
  in
  let run o d r ins = handle (Cmd_publish.run ~old_source_dir:o ~dry_run:d ~registry:r ~insecure:ins ()) in
  Cmd.v (Cmd.info "publish" ~doc:"Validate and publish the current package"
           ~man:[ `S Manpage.s_description;
                  `P "Authenticates with the key $(b,forge login) stored in the OS credential \
                      store. $(b,FORGE_TOKEN) is used only in CI ($(b,CI) or \
                      $(b,GITHUB_ACTIONS) set to true); elsewhere it is ignored with a warning." ])
    Term.(const run $ old_source $ dry_run $ registry $ insecure)

(* ---------------------------------------------------------------- forge retire *)

let retire_cmd =
  let version_arg =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"VERSION" ~doc:"Version to retire, e.g. 1.2.3")
  in
  let reason =
    Arg.(value & opt string "" &
         info ["reason"] ~docv:"TEXT" ~doc:"Retirement reason (stored on the registry)")
  in
  let registry =
    Arg.(value & opt (some string) None &
         info ["registry"] ~docv:"URL"
           ~doc:"Registry base URL (default: $(b,FORGE_REGISTRY) env var, or https://forgepm.org)")
  in
  let insecure =
    Arg.(value & flag & info ["insecure"]
           ~doc:"Allow a http:// registry (local dev only)")
  in
  let run v r reg ins = handle (Cmd_retire.run ~version:v ~reason:r ~registry:reg ~insecure:ins ()) in
  Cmd.v (Cmd.info "retire" ~doc:"Retire a published version of the current package")
    Term.(const run $ version_arg $ reason $ registry $ insecure)

(* ---------------------------------------------------------- forge login/out *)

let login_cmd =
  let registry =
    Arg.(value & opt (some string) None &
         info ["registry"] ~docv:"URL"
           ~doc:"Registry base URL (default: $(b,FORGE_REGISTRY) env var, or https://forgepm.org)")
  in
  let ttl_days =
    Arg.(value & opt int 30 &
         info ["ttl-days"] ~docv:"N" ~doc:"Key lifetime in days (1-90, default 30)")
  in
  let allow_retire =
    Arg.(value & flag & info ["allow-retire"]
           ~doc:"Also grant the 'retire' permission (off by default)")
  in
  let insecure =
    Arg.(value & flag & info ["insecure"]
           ~doc:"Allow a http:// registry on localhost (local dev only)")
  in
  let run r t ar ins =
    handle (Cmd_login.run ~registry:r ~ttl_days:t ~allow_retire:ar ~insecure:ins ())
  in
  Cmd.v (Cmd.info "login"
           ~doc:"Log in to a registry in your browser and store a short-lived publish key in the OS credential store"
           ~man:[ `S Manpage.s_description;
                  `P "Shows a one-time code and opens the registry in your browser, where you sign \
                      in as usual and approve the login. The resulting API key goes into the macOS \
                      Keychain (or libsecret on Linux) and is never printed. $(b,forge publish) \
                      then uses it automatically.";
                  `P "Needs an interactive terminal: it cannot be run from a script, a pipe, \
                      CI or a coding agent. In CI, set $(b,FORGE_TOKEN) instead." ])
    Term.(const run $ registry $ ttl_days $ allow_retire $ insecure)

let logout_cmd =
  let registry =
    Arg.(value & opt (some string) None &
         info ["registry"] ~docv:"URL"
           ~doc:"Registry base URL (default: $(b,FORGE_REGISTRY) env var, or https://forgepm.org)")
  in
  let insecure =
    Arg.(value & flag & info ["insecure"]
           ~doc:"Allow a http:// registry (local dev only)")
  in
  let run r ins = handle (Cmd_logout.run ~registry:r ~insecure:ins ()) in
  Cmd.v (Cmd.info "logout"
           ~doc:"Revoke this machine's login key and remove it from the OS credential store")
    Term.(const run $ registry $ insecure)

(* -------------------------------------------------------------- forge install *)

(* Offline, a clone is refused by the OCaml code. *)
let archive_program args fallback = if Net_gate.is_offline () then fallback () else March_program.run_or args fallback
let named = function Some n -> [ "--"; n ] | None -> []

let install_cmd =
  let arg =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"NAME[@REF]"
           ~doc:"Archive to install. REF may be a version, local path, or git URL (with optional #branch).")
  in
  let force =
    Arg.(value & flag & info ["force"] ~doc:"Reinstall even if already installed")
  in
  let no_verify =
    Arg.(value & flag & info ["no-verify"] ~doc:"Skip checksum verification")
  in
  let run a f v =
    archive_program ([ "install" ] @ (if f then [ "--force" ] else []) @ [ "--"; a ]) (fun () -> handle (Cmd_archive.run_install a ~force:f ~no_verify:v)) in
  Cmd.v (Cmd.info "install" ~doc:"Install a forge archive globally")
    Term.(const run $ arg $ force $ no_verify)

(* ------------------------------------------------------------ forge uninstall *)

let uninstall_cmd =
  let name =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"NAME" ~doc:"Archive to remove")
  in
  let run n = March_program.run_or [ "uninstall"; "--"; n ] (fun () -> handle (Cmd_archive.run_uninstall n)) in
  Cmd.v (Cmd.info "uninstall" ~doc:"Remove a globally installed archive")
    Term.(const run $ name)

(* ------------------------------------------------------------- forge archives *)

let archives_cmd =
  Cmd.v (Cmd.info "archives" ~doc:"List installed forge archives")
    Term.(const (fun () -> March_program.run_or [ "archives" ] (fun () -> Cmd_archive.run_list ())) $ const ())

(* --------------------------------------------------------------- forge update *)

let update_cmd =
  let name =
    Arg.(value & pos 0 (some string) None &
         info [] ~docv:"NAME" ~doc:"Archive to update (omit to update all)")
  in
  let run n = archive_program ("update" :: named n) (fun () -> handle (Cmd_archive.run_update n)) in
  Cmd.v (Cmd.info "update" ~doc:"Update one or all installed archives")
    Term.(const run $ name)

(* --------------------------------------------------------------- forge verify *)

let verify_cmd =
  let name =
    Arg.(value & pos 0 (some string) None &
         info [] ~docv:"NAME" ~doc:"Archive to verify (omit to verify all)")
  in
  let run n = March_program.run_or ("verify" :: named n) (fun () -> handle (Cmd_archive.run_verify n)) in
  Cmd.v (Cmd.info "verify" ~doc:"Verify integrity of installed archives")
    Term.(const run $ name)

(* ------------------------------------------------------------- forge toolchain *)

(* A command that is nothing but network: offline, the OCaml code refuses. *)
let online_program args fallback = if Net_gate.is_offline () then fallback () else March_program.run_or args fallback

let toolchain_cmd =
  let install_sub =
    let version =
      Arg.(value & pos 0 (some string) None &
           info [] ~docv:"VERSION"
             ~doc:"Release to install: a tag ($(b,v0.1.0), $(b,nightly-YYYYMMDD)), \
                   $(b,nightly) for the latest nightly, or omit for the latest stable.")
    in
    (* Offline there is nothing to download, and the refusal is here. *)
    let run v =
      online_program ([ "toolchain"; "install" ] @ (match v with Some v -> [ "--"; v ] | None -> [])) (fun () -> handle (Toolchain.install v)) in
    Cmd.v (Cmd.info "install" ~doc:"Download and install a March toolchain")
      Term.(const run $ version)
  in
  let use_sub =
    let version =
      Arg.(required & pos 0 (some string) None &
           info [] ~docv:"VERSION" ~doc:"Installed toolchain to activate")
    in
    let run v = March_program.run_or [ "toolchain"; "use"; "--"; v ] (fun () -> handle (Toolchain.use v)) in
    Cmd.v (Cmd.info "use" ~doc:"Switch the active March toolchain")
      Term.(const run $ version)
  in
  let list_sub =
    let remote =
      Arg.(value & flag &
           info ["remote"] ~doc:"List versions available to install from GitHub releases")
    in
    let run r =
      if r then online_program [ "toolchain"; "list"; "--remote" ] (fun () -> handle (Toolchain.list_remote ()))
      else March_program.run_or [ "toolchain"; "list" ] (fun () -> handle (Toolchain.list ()))
    in
    Cmd.v (Cmd.info "list" ~doc:"List installed March toolchains ($(b,--remote): installable versions)")
      Term.(const run $ remote)
  in
  let uninstall_sub =
    let version =
      Arg.(required & pos 0 (some string) None &
           info [] ~docv:"VERSION" ~doc:"Toolchain to remove")
    in
    let run v = March_program.run_or [ "toolchain"; "uninstall"; "--"; v ] (fun () -> handle (Toolchain.uninstall v)) in
    Cmd.v (Cmd.info "uninstall" ~doc:"Remove an installed March toolchain")
      Term.(const run $ version)
  in
  let pin_sub =
    let version =
      Arg.(required & pos 0 (some string) None &
           info [] ~docv:"VERSION" ~doc:"Version to pin for this project (writes .march-version)")
    in
    let run v = March_program.run_or [ "toolchain"; "pin"; "--"; v ] (fun () -> handle (Toolchain.pin v)) in
    Cmd.v (Cmd.info "pin" ~doc:"Pin a March version for this project via .march-version")
      Term.(const run $ version)
  in
  let which_sub =
    Cmd.v (Cmd.info "which" ~doc:"Show which toolchain a build here resolves to")
      Term.(const (fun () -> March_program.run_or [ "toolchain"; "which" ] (fun () -> handle (Toolchain.which ()))) $ const ())
  in
  Cmd.group (Cmd.info "toolchain" ~doc:"Manage installed March compiler versions")
    [ install_sub; use_sub; list_sub; uninstall_sub; pin_sub; which_sub ]

(* ------------------------------------------------------------- forge upgrade *)

let upgrade_cmd =
  Cmd.v (Cmd.info "upgrade" ~doc:"Install the latest March and make it the active toolchain")
    Term.(const (fun () -> online_program [ "upgrade" ] (fun () -> handle (Toolchain.upgrade ()))) $ const ())

(* ------------------------------------------------------------- forge watch *)

let watch_cmd =
  let action =
    Arg.(value & pos 0 string "build" &
         info [] ~docv:"ACTION" ~doc:"What to rerun on change: $(b,build), $(b,test), or $(b,run).")
  in
  let interval =
    Arg.(value & opt int 300 & info ["interval"] ~docv:"MS" ~doc:"Poll interval in milliseconds.")
  in
  let clear =
    Arg.(value & flag & info ["clear"] ~doc:"Clear the screen before each run.")
  in
  let target =
    Arg.(value & opt (some string) None &
         info ["target"] ~docv:"TARGET"
           ~doc:"Compilation target: native (default), js, wasm32-unknown-unknown. \
                 Use $(b,js) to rebuild an ES module (.mjs) on each change.")
  in
  let run a i c tgt = handle (Cmd_watch.run ~action:a ~interval:i ~clear:c ?target:tgt ()) in
  Cmd.v (Cmd.info "watch" ~doc:"Rebuild/retest/rerun on source changes")
    Term.(const run $ action $ interval $ clear $ target)

(* ---------------------------------------------------------- forge licenses *)

let licenses_cmd =
  let json = Arg.(value & flag & info ["json"] ~doc:"Emit as JSON.") in
  let strict = Arg.(value & flag & info ["strict"] ~doc:"Exit non-zero if any dependency has no license.") in
  let run j s =
    March_program.run_or ("licenses" :: (if j then [ "--json" ] else []) @ (if s then [ "--strict" ] else []))
      (fun () -> handle (Cmd_licenses.run ~json:j ~strict:s ()))
  in
  Cmd.v (Cmd.info "licenses" ~doc:"List each dependency and its declared license")
    Term.(const run $ json $ strict)

(* --------------------------------------------------- forge version / release *)

let version_cmd =
  let spec =
    Arg.(value & pos 0 string "" &
         info [] ~docv:"BUMP" ~doc:"$(b,patch), $(b,minor), $(b,major), or an explicit $(b,X.Y.Z); omit to print the current version.")
  in
  let tag = Arg.(value & flag & info ["tag"] ~doc:"Commit the bump and create a git tag $(b,vX.Y.Z).") in
  (* Moved to March: see forge/lib/march_program.ml.  `--` so that the
     version is read as one whatever it looks like. *)
  let run s t =
    March_program.run_or ("version" :: (if t then [ "--tag" ] else []) @ (if s = "" then [] else [ "--"; s ]))
      (fun () -> handle (Cmd_version.run ~spec:s ~tag:t ()))
  in
  Cmd.v (Cmd.info "version" ~doc:"Print or bump the project version")
    Term.(const run $ spec $ tag)

let release_cmd =
  let bump =
    Arg.(value & opt string "patch" &
         info ["bump"] ~docv:"KIND" ~doc:"Version bump for the release: patch|minor|major.")
  in
  let tag_run b = handle (Cmd_release.run ~bump:b ()) in
  let tag_doc = "Guarded release: clean tree -> build -> test -> bump + tag" in
  let tag_term = Term.(const tag_run $ bump) in
  let tag_cmd = Cmd.v (Cmd.info "tag" ~doc:tag_doc) tag_term in
  let build_cmd =
    let target =
      Arg.(value & opt (some string) None &
           info ["target"] ~docv:"T"
             ~doc:"Cross target (linux/amd64, linux/arm64; needs zig), as $(b,forge build --target). \
                   Default: this machine.")
    in
    let profile =
      Arg.(value & opt string "release" &
           info ["profile"] ~docv:"P"
             ~doc:"$(b,release) (default, $(b,--opt 2)) or $(b,debug).")
    in
    let tar = Arg.(value & flag & info ["tar"] ~doc:"Also write the tarball next to the directory.") in
    let run target profile tar =
      match Cmd_release_build.build ?target ~profile ~tar () with
      | Ok (dir, tarball) ->
        Printf.printf "release: %s\n%!" dir;
        Option.iter (Printf.printf "release: %s\n%!") tarball
      | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
    in
    Cmd.v (Cmd.info "build"
             ~doc:"Build the app and lay out a self-contained release directory \
                   .march/release/APP-VERSION-TARGET/ with a bin/APP launcher (start, daemon, \
                   stop, restart, pid, version, ping, status, rpc, shell, observe, diagnose)")
      Term.(const run $ target $ profile $ tar)
  in
  Cmd.group ~default:tag_term
    (Cmd.info "release"
       ~doc:"Release: $(b,forge release build) lays out a deployable bundle; \
             $(b,forge release) [--bump] (or $(b,tag)) is the guarded clean-tree -> build -> test -> bump + tag")
    [build_cmd; tag_cmd]

(* ------------------------------------------------------------- forge bench *)

let bench_cmd =
  let name =
    Arg.(value & pos 0 string "" &
         info [] ~docv:"NAME" ~doc:"Run only benchmarks whose name contains this substring.")
  in
  let json = Arg.(value & flag & info ["json"] ~doc:"Emit timings as JSON.") in
  let run n j = handle (Cmd_bench.run ~filter:n ~json:j ()) in
  Cmd.v (Cmd.info "bench" ~doc:"Compile and run benchmarks under bench/")
    Term.(const run $ name $ json)

(* --------------------------------------------------------- forge tree / why *)

let tree_cmd =
  let cycles =
    Arg.(value & flag &
         info ["cycles"] ~doc:"List the packages that depend on themselves, instead of the tree")
  in
  Cmd.v (Cmd.info "tree" ~doc:"Print the project dependency tree")
    Term.(const (fun cycles ->
        (* Moved to March: see forge/lib/march_program.ml. *)
        March_program.run_or ("tree" :: (if cycles then [ "--cycles" ] else []))
          (fun () -> handle (Cmd_tree.run_tree ~cycles ()))) $ cycles)

let outdated_cmd =
  Cmd.v (Cmd.info "outdated"
           ~doc:"Show dependencies that have a newer version available in the registry")
    Term.(const (fun () -> handle (Cmd_outdated.run ())) $ const ())

let impact_cmd =
  let name =
    Arg.(required & pos 0 (some string) None & info [] ~docv:"PACKAGE" ~doc:"The dependency to compare")
  in
  let wanted =
    Arg.(value & opt (some string) None &
         info ["to"] ~docv:"VERSION"
           ~doc:"Compare with this release, or, for a git dependency, this tag, branch or commit. \
                 Without it: the newest release, or the head of the branch the project follows")
  in
  let path =
    Arg.(value & opt (some string) None &
         info ["path"] ~docv:"DIR" ~doc:"Compare with the copy of the package in $(docv)")
  in
  let all =
    Arg.(value & flag & info ["all"] ~doc:"List the changes the project does not use, too")
  in
  let run name wanted path all =
    match Cmd_impact.run ~all ?path ?wanted ~name () with
    | Ok 0 -> ()
    | Ok status -> exit status
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "impact"
           ~doc:"Show what another version of a dependency would change for this project"
           ~man:[
             `S Manpage.s_description;
             `P "Typechecks the project with the other version in place of the installed one, and \
                 changes nothing on disk. Lists the code that would stop compiling, with the change \
                 behind each error, and the code that still compiles but would run changed code. \
                 Exits with status 1 when something would stop compiling.";
             `S Manpage.s_examples;
             `Pre "  forge impact netlib                # the newest release\n\
                  \  forge impact netlib --to 2.1.0\n\
                  \  forge impact netlib --path ../netlib" ])
    Term.(const run $ name $ wanted $ path $ all)

let why_cmd =
  let name =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"PACKAGE" ~doc:"Dependency to explain")
  in
  let explain =
    Arg.(value & flag &
         info ["explain"]
           ~doc:"Print one proof, step by step, instead of every path: each line is a fact, \
                 indented under the fact it supports, with the rule that derived it")
  in
  (* Moved to March: see forge/lib/march_program.ml.  `--` so that the
     package is read as one whatever it looks like. *)
  let run explain n =
    March_program.run_or ("why" :: (if explain then [ "--explain" ] else []) @ [ "--"; n ])
      (fun () -> handle (Cmd_tree.run_why ~explain n))
  in
  Cmd.v (Cmd.info "why" ~doc:"Show why a package is in the dependency graph")
    Term.(const run $ explain $ name)

(* ------------------------------------------------------------------ forge init *)

let init_cmd =
  Cmd.v (Cmd.info "init" ~doc:"Initialize a forge.toml in the current directory")
    Term.(const (fun () ->
        (* Moved to March: see forge/lib/march_program.ml. *)
        March_program.run_or [ "init" ] (fun () -> handle (Cmd_init.run ()))) $ const ())

(* --------------------------------------------------------------- forge compile *)

let compile_cmd =
  let file =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"FILE" ~doc:"Path to the .march source file to compile")
  in
  let run f = March_program.run_or [ "compile"; "--"; f ] (fun () -> handle (Cmd_compile.run ~file:f ())) in
  Cmd.v (Cmd.info "compile"
           ~doc:"Compile a single .march file and dump all compiler phases to trace/phases/phases.json")
    Term.(const run $ file)

(* ------------------------------------------------------------------- forge doc *)

let doc_cmd =
  let output =
    Arg.(value & opt string "doc" &
         info ["o"; "output"] ~docv:"DIR"
           ~doc:"Output directory for generated HTML (default: doc)")
  in
  let private_ =
    Arg.(value & flag & info ["private"] ~doc:"Include private functions in output")
  in
  let stdlib_only =
    Arg.(value & flag & info ["stdlib"] ~doc:"Document stdlib only (skip project sources)")
  in
  let try_it =
    Arg.(value & flag & info ["try-it"]
           ~doc:"Add \"Try it\" buttons that run opted-in examples in an in-browser REPL \
                 (modules marked $(b,doc: try), fences tagged $(b,march try)); \
                 the REPL is loaded from $(b,--site-base)/assets/march-repl.js")
  in
  let site_base =
    Arg.(value & opt string "" & info ["site-base"] ~docv:"PATH"
           ~doc:"Site root the in-browser REPL assets are served under, for $(b,--try-it) \
                 (default: the site root)")
  in
  let run o p s t b =
    handle (Cmd_doc.run ~output_dir:o ~include_private:p ~stdlib_only:s ~try_it:t ~site_base:b ()) in
  Cmd.v (Cmd.info "doc" ~doc:"Generate HTML documentation from March source files")
    Term.(const run $ output $ private_ $ stdlib_only $ try_it $ site_base)

(* --------------------------------------------------------------- forge notebook *)

(* One plain command, not a Cmdliner group: a group reads the first positional
   argument as a subcommand name, so `forge notebook FILE.scrollmd` was the
   usage error "unknown command FILE.scrollmd. Must be serve". `serve` is
   recognised here as the first positional word instead. *)
let notebook_cmd =
  let args =
    Arg.(value & pos_all string [] &
         info [] ~docv:"[serve] [FILE.scrollmd]"
           ~doc:"Path to the notebook file. With no file, a live server starts on a fresh                  temporary notebook. A leading $(b,serve) starts the live server                  (the same as $(b,--serve)); the file is then opened, or created if missing.")
  in
  let output =
    Arg.(value & opt (some string) None &
         info ["o"; "output"] ~docv:"FILE.html"
           ~doc:"Output HTML path (default: <input>.html)")
  in
  let serve_flag =
    Arg.(value & flag & info ["serve"; "s"] ~doc:"Start the live server instead of rendering")
  in
  let port =
    Arg.(value & opt int 4040 &
         info ["port"; "p"] ~docv:"PORT" ~doc:"Port for the live server (default: 4040)")
  in
  let no_open =
    Arg.(value & flag & info ["no-open"] ~doc:"Do not automatically open the browser (live server)")
  in
  let run args o s p n =
    let serve i = handle (Cmd_notebook.run_serve ~input:i ~port:p ~no_open:n ()) in
    let too_many () = handle (Error "forge notebook takes one notebook file") in
    match args with
    | "serve" :: rest ->
      (match rest with
       | [] -> serve None
       | [f] -> serve (Some f)
       | _ -> too_many ())
    | [] -> serve None   (* no file: the live server on a fresh notebook *)
    | [f] -> if s then serve (Some f) else handle (Cmd_notebook.run_render ~input:f ~output:o ())
    | _ -> too_many ()
  in
  Cmd.v
    (Cmd.info "notebook"
       ~doc:"Open or create a March notebook. \
             With no arguments, starts a live notebook server (like Livebook). \
             With FILE.scrollmd, renders to HTML or starts the live server with --serve.")
    Term.(const run $ args $ output $ serve_flag $ port $ no_open)

(* ------------------------------------------------------------------ forge phases *)

let phases_cmd =
  let port =
    Arg.(value & opt int 7777 &
         info ["port"; "p"] ~docv:"PORT" ~doc:"Port to serve on (default: 7777)")
  in
  let run p = Cmd_phases.run ~port:p () in
  Cmd.v (Cmd.info "phases"
           ~doc:"Serve the phase viewer for --dump-phases output at http://localhost:PORT")
    Term.(const run $ port)

(* ------------------------------------------------------------------ forge facts *)

let facts_cmd =
  let rules =
    Arg.(value & opt (some string) None &
         info ["rules"] ~docv:"FILE"
           ~doc:"Run the Datalog rules in $(docv) over the facts and print every answer to GOAL")
  in
  let goal =
    Arg.(value & pos 0 (some string) None &
         info [] ~docv:"GOAL"
           ~doc:"With $(b,--rules): one atom to answer, such as $(b,'reaches(\\\"App.main\\\", X)')")
  in
  let why_cap =
    Arg.(value & opt (some string) None &
         info ["why-cap"] ~docv:"CAPABILITY"
           ~doc:"List the functions that $(b,main) reaches whose own code needs $(docv), a wider \
                 capability or a part of it, each with the chain of references that reaches it")
  in
  let from =
    Arg.(value & opt (some string) None &
         info ["from"] ~docv:"FUNCTION"
           ~doc:"With $(b,--why-cap): start from this function, named as the facts name it \
                 ($(b,Mod.fn)), instead of $(b,main)")
  in
  let all =
    Arg.(value & flag &
         info ["all"] ~doc:"With $(b,--why-cap): list the stdlib's functions too, not only their count")
  in
  let explain =
    Arg.(value & flag &
         info ["explain"]
           ~doc:"Print a proof under each answer: each line is a fact, indented under the fact it \
                 supports, with the rule that derived it")
  in
  let fail m = Printf.eprintf "error: %s\n%!" m; exit 1 in
  let finish = function Ok 0 -> () | Ok status -> exit status | Error m -> fail m in
  let obligations =
    Arg.(value & flag &
         info ["obligations"]
           ~doc:"Print $(b,obligation) facts too: each contract the refinement checker looked at, and \
                 its verdict. Needs z3. $(b,--rules) collects them by itself when the rules read them")
  in
  let actors =
    Arg.(value & flag &
         info ["actors"]
           ~doc:"List the actors that may wait for each other's answers for good, the messages no \
                 code makes and the actors no code starts")
  in
  let run rules goal why_cap from all explain obligations actors =
    if actors then begin
      if rules <> None || goal <> None || why_cap <> None || from <> None || all || explain || obligations then
        fail "--actors is a question of its own and takes no other option";
      finish (Cmd_facts.actors ())
    end else begin
    if obligations && (rules <> None || why_cap <> None) then
      fail "--obligations is for printing the facts; --rules collects them when the rules read them";
    match rules, why_cap with
    | Some _, Some _ -> fail "--rules and --why-cap are two questions; ask one at a time"
    | Some rules, None ->
      if from <> None || all then fail "--from and --all belong to --why-cap"
      else (match goal with
          | None -> fail "--rules needs a goal, such as 'reaches(\"App.main\", X)'"
          | Some goal -> finish (Cmd_facts.query ~explain ~rules ~goal ()))
    | None, Some cap ->
      if goal <> None then fail "--why-cap takes no goal"
      else finish (Cmd_facts.why_cap ~explain ~all ?from ~cap ())
    | None, None ->
      if goal <> None || from <> None || all || explain then
        fail "a goal, --from, --all and --explain need --rules or --why-cap"
      else finish (Cmd_facts.print ~obligations ())
    end
  in
  Cmd.v (Cmd.info "facts"
           ~doc:"Print what the compiler knows about the project as facts, or run Datalog rules over them"
           ~man:[
             `S Manpage.s_description;
             `P "Prints one fact per line, fields separated by tabs: the project's functions, what \
                 each refers to, the capabilities each needs, and the package each module belongs \
                 to. $(b,march facts) gives the compiler's part; forge adds the packages. Nothing \
                 is built.";
             `S Manpage.s_examples;
             `Pre "  forge facts                                  # every fact\n\
                  \  forge facts --why-cap IO.Network             # where main reaches the network\n\
                  \  forge facts --why-cap IO.FileWrite --from Store.save --explain\n\
                  \  forge facts --actors                         # may actors block each other?\n\
                  \  forge facts --rules rules.dl 'dead(F)'       # your own rules" ])
    Term.(const run $ rules $ goal $ why_cap $ from $ all $ explain $ obligations $ actors)

(* ------------------------------------------------------------------ forge query *)

let query_cmd =
  let args =
    Arg.(value & pos_all string [] &
         info [] ~docv:"QUERY"
           ~doc:"The query and its arguments, then an optional $(b,.march) file \
                 (default: the project's entry file): $(b,fn NAME), $(b,origin NAME), \
                 $(b,callers NAME), $(b,callees NAME), $(b,repr TYPE), $(b,verify), \
                 $(b,key), $(b,why-miss). Compiler flags go after $(b,--).")
  in
  let release =
    Arg.(value & flag & info ["release"]
           ~doc:"Ask about the release build ($(b,--opt 2)), as $(b,forge build --release)")
  in
  let target =
    Arg.(value & opt (some string) None &
         info ["target"] ~docv:"TARGET"
           ~doc:"Ask about the build for this target, as $(b,forge build --target)")
  in
  let at =
    Arg.(value & opt (some string) None &
         info ["at"] ~docv:"PASS"
           ~doc:"With $(b,fn): show the function as it was after this pass")
  in
  let json =
    Arg.(value & flag & info ["json"] ~doc:"Print one JSON object instead of text")
  in
  let run args r tgt at j =
    handle (Cmd_query.run ~release:r ?target:tgt ?at ~json:j args)
  in
  Cmd.v (Cmd.info "query"
           ~doc:"Ask the compiler one question about the project's build (march query)"
           ~man:[
             `S Manpage.s_description;
             `P "Runs $(b,march query) with the project's entry file, library path and \
                 build flags, so the answer describes the build $(b,forge build) would run. \
                 Nothing is built, written or downloaded.";
             `S Manpage.s_examples;
             `Pre "  forge query fn Server.handle               # a function, at the last pass that changed it\n\
                  \  forge query fn Server.handle --at tir-perceus\n\
                  \  forge query origin Server.handle\\$apply\\$3   # where a lambda's apply fn came from\n\
                  \  forge query callers Server.handle\n\
                  \  forge query verify --json                  # the TIR verifier over every stage\n\
                  \  forge query why-miss --release             # why the release build is not cached\n\
                  \  forge query fn main src/app.march -- --no-opt";
           ])
    Term.(const run $ args $ release $ target $ at $ json)

(* --------------------------------------------------------------- forge cap *)

let cap_query_cmd =
  let dir =
    Arg.(value & opt (some string) None &
         info ["dir"] ~docv:"DIR"
           ~doc:"Root directory to scan (defaults to project root).")
  in
  let run d =
    match Cmd_cap.query ~dir:d () with
    | Ok () -> ()
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "query"
           ~doc:"Print a capability and typestate summary for all .march files")
    Term.(const run $ dir)

let cap_coverage_cmd =
  let dir =
    Arg.(value & opt (some string) None &
         info ["dir"] ~docv:"DIR"
           ~doc:"Root directory to scan (defaults to project root).")
  in
  let run d =
    match Cmd_cap.coverage ~dir:d () with
    | Ok () -> ()
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "coverage"
           ~doc:"Report which declared capabilities have test coverage (static analysis)")
    Term.(const run $ dir)

let cap_inspect_cmd =
  let bin =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"BINARY"
           ~doc:"Compiled March executable to audit.")
  in
  let json =
    Arg.(value & flag &
         info ["json"] ~doc:"Machine-readable output (coverage is always included).")
  in
  let deny =
    Arg.(value & opt_all string [] &
         info ["deny"] ~docv:"CAP"
           ~doc:"Fail if the binary holds CAP or anything it subsumes (repeatable).")
  in
  let allow_only =
    Arg.(value & opt (some (list string)) None &
         info ["allow-only"] ~docv:"CAPS"
           ~doc:"Fail if the binary holds any capability outside this comma-separated set.")
  in
  let allow_foreign =
    Arg.(value & flag &
         info ["allow-foreign"]
           ~doc:"Let the gate pass on a binary containing foreign (FFI) code. \
                 Without this, --deny/--allow-only fail closed on any binary \
                 whose coverage is not full.")
  in
  let strict =
    Arg.(value & flag &
         info ["strict"]
           ~doc:"Re-check the capability ceiling from the artifact: fail if \
                 any module uses a capability it did not declare. Fails \
                 closed on a binary that carries no attribution.")
  in
  let run bin json deny allow_only allow_foreign strict =
    match Cmd_cap.inspect ~bin ~json ~deny ~allow_only ~allow_foreign ~strict () with
    | Ok () -> ()
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "inspect"
           ~doc:"List the capabilities of a compiled March executable")
    Term.(const run $ bin $ json $ deny $ allow_only $ allow_foreign $ strict)

let cap_run_cmd =
  let bin =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"BINARY" ~doc:"Compiled March executable to run.")
  in
  let args =
    Arg.(value & pos_right 0 string [] &
         info [] ~docv:"ARGS" ~doc:"Arguments passed to the program.")
  in
  let allow_only =
    Arg.(value & opt (some (list string)) None &
         info ["allow-only"] ~docv:"CAPS"
           ~doc:"Grant only these capabilities, overriding the binary's own \
                 claim. Use this for untrusted code: a policy derived from the \
                 binary defeats under-claiming only, since a hostile binary is \
                 free to over-claim.")
  in
  let run bin args allow_only =
    match Cmd_cap.cap_run ~bin ~args ~allow_only () with
    | Ok () -> ()
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "run"
           ~doc:"Run a compiled binary under an OS-enforced capability sandbox")
    Term.(const run $ bin $ args $ allow_only)

let cap_cmd =
  Cmd.group (Cmd.info "cap"
               ~doc:"Capability and typestate inspection")
    [cap_query_cmd; cap_coverage_cmd; cap_inspect_cmd; cap_run_cmd]

(* ------------------------------------------------------------- forge audit *)

let audit_cmd =
  let release =
    Arg.(value & opt (some string) None & info ["release"] ~docv:"PACKAGE@VERSION"
           ~doc:"Inspect a published registry release.")
  in
  let against =
    Arg.(value & opt (some string) None & info ["against"] ~docv:"VERSION"
           ~doc:"Compare the release with another published version of the same package.")
  in
  let verify_download =
    Arg.(value & flag & info ["verify-download"]
           ~doc:"Check each downloaded release tarball against the registry SHA-256.")
  in
  let code_diff =
    Arg.(value & flag & info ["code-diff"]
           ~doc:"Include a plain unified source diff. Requires --against and verifies both downloads.")
  in
  let json =
    Arg.(value & flag & info ["json"] ~doc:"Emit a machine-readable release audit.")
  in
  let registry =
    Arg.(value & opt (some string) None & info ["registry"] ~docv:"URL"
           ~doc:"Registry URL for release audits. Defaults to FORGE_REGISTRY or https://forgepm.org.")
  in
  let insecure =
    Arg.(value & flag & info ["insecure"]
           ~doc:"Allow an HTTP registry for a release audit.")
  in
  let record =
    Arg.(value & flag &
         info ["record"]
           ~doc:"Record the current capability set as the baseline \
                 (writes forge.caps.lock). Use this to accept a reviewed change.")
  in
  let inferred =
    Arg.(value & flag &
         info ["inferred"]
           ~doc:"Infer each dependency's capability set from its code instead \
                 of reading its $(b,needs) declarations. Catches a capability \
                 builtin called directly in a body with no matching \
                 $(b,needs) — which the compiler only warns about — at the \
                 cost of requiring each dependency to typecheck cleanly. \
                 Neither mode covers capabilities reached through FFI; \
                 $(b,forge cap inspect <binary>) is the sound check for a \
                 built artifact.")
  in
  let allow_unanalyzable =
    Arg.(value & flag &
         info ["allow-unanalyzable"]
           ~doc:"With $(b,--inferred): gate on the dependencies that CAN be \
                 analyzed instead of failing on the ones that cannot. Every \
                 unanalyzable dependency is still listed, with the reason, \
                 and is never treated as asking for nothing: $(b,--record) \
                 leaves it out of forge.caps.lock (keeping any set recorded \
                 for it earlier), and the check sets its baseline entry \
                 aside. Lets a project adopt the gate before its whole \
                 dependency graph typechecks.")
  in
  let laws =
    Arg.(value & flag &
         info ["laws"]
           ~doc:"Instead of the capability audit, report law coverage for the \
                 package's own source files: which pure functions no admitted \
                 law covers. Needs no forge.caps.lock; exits 0 unless a check \
                 fails.")
  in
  let strength =
    Arg.(value & flag &
         info ["strength"]
           ~doc:"With $(b,--laws): also list the small edits to each covered \
                 function's body that every law covering it still accepts.")
  in
  let why =
    Arg.(value & opt (some string) None &
         info ["why"] ~docv:"CAPABILITY"
           ~doc:"Instead of comparing against the baseline, list every dependency \
                 that needs $(docv) (or a wider capability, or a part of it), with \
                 its grant and each dependency path from the project to it. \
                 Combines with $(b,--inferred). Runs in the forge-march program.")
  in
  let explain =
    Arg.(value & flag &
         info ["explain"]
           ~doc:"With $(b,--why): print one proof per answer instead of the paths: \
                 the facts and the rule behind each step.")
  in
  let narrow =
    Arg.(value & flag &
         info ["narrow"]
           ~doc:"Instead of comparing against the baseline, propose for each \
                 dependency the smallest $(b,grant) that covers what the \
                 project's code and tests reach in it, with the call chain \
                 behind each capability, and list the project's own modules \
                 whose $(b,needs) is wider than their code. Changes nothing \
                 without $(b,--apply). Runs in the forge-march program.")
  in
  let apply =
    Arg.(value & flag &
         info ["apply"]
           ~doc:"With $(b,--narrow): write the proposals into forge.toml and \
                 narrow the project's own $(b,needs) lines. The project is then \
                 checked, tests included, and every file is put back if that \
                 fails. Never widens a grant.")
  in
  let paths =
    Arg.(value & flag &
         info ["paths"]
           ~doc:"Instead of comparing what each dependency declares, list the \
                 calls from the project into its dependencies that reach a \
                 capability they did not reach when forge.caps.lock was \
                 recorded, each with one call chain. Only reports: exits 0 \
                 whatever it finds. Runs in the forge-march program.")
  in
  let run r inferred allow_unanalyzable laws strength why explain narrow apply paths release against verify_download code_diff json registry insecure =
    let result =
      match release with
      | Some _ when r || inferred || allow_unanalyzable || laws || strength || Option.is_some why || explain || narrow || apply || paths ->
          Error "--release cannot be combined with local capability or law audit options"
      | Some spec ->
          let registry = Option.value ~default:(Registry_query.registry_base_url ()) registry in
          Result.map (fun () -> 0)
            (Cmd_audit_release.run ~spec ~against ~registry ~insecure ~verify_download ~with_diff:code_diff ~json)
      | None when Option.is_some against || verify_download || code_diff || json
                   || Option.is_some registry || insecure ->
          Error "release audit options require --release PACKAGE@VERSION"
      | None when paths ->
          if r || inferred || allow_unanalyzable || laws || strength || Option.is_some why || explain || narrow || apply then
            Error "--paths is a report of its own: it cannot be combined with other audit options"
          else Cmd_audit_paths.report ()
      | None when narrow ->
          if r || inferred || allow_unanalyzable || laws || strength || Option.is_some why || explain then
            Error "--narrow is a report of its own: it cannot be combined with other audit options"
          else begin
            match March_program.run ("audit-narrow" :: (if apply then [ "--apply" ] else [])) with
            | Some status -> Ok status
            | None ->
              Error
                "--narrow runs in the forge-march program, which was not found next to forge (or \
                 FORGE_MARCH_BIN is `off`). Set FORGE_MARCH_BIN to its path."
          end
      | None when apply -> Error "--apply needs --narrow"
      | None ->
          match Cmd_audit.laws_flags ~laws ~strength, why with
          | Error e, _ -> Error e
          | Ok (), Some _ when r || allow_unanalyzable || laws ->
            Error "--why only asks a question: it cannot be combined with --record, --allow-unanalyzable or --laws"
          | Ok (), None when explain -> Error "--explain only applies with --why CAPABILITY"
          | Ok (), Some cap -> Cmd_audit.why ~inferred ~explain ~cap ()
          | Ok (), None ->
            if laws then Cmd_audit.run_laws ~strength ()
            else begin
              (* The audit is in the forge-march program.  It exits 3, with
                 nothing printed, when the toolchain's `march` cannot answer
                 it (no `march caps --declared`, or a pin that is not
                 installed): then, and with no program, the OCaml audit. *)
              let flag on name = if on then [ name ] else [] in
              match March_program.run
                      ("audit" :: flag r "--record" @ flag inferred "--inferred"
                       @ flag allow_unanalyzable "--allow-unanalyzable") with
              | Some status when status <> 3 -> Ok status
              | None -> Cmd_audit.run ~record_mode:r ~inferred ~allow_unanalyzable ()   (* no program: no calls either *)
              | Some _ ->
                (match Sys.getenv_opt "FORGE_MARCH_TRACE" with
                 | Some v when v <> "" && v <> "0" ->
                   prerr_endline "forge: the toolchain cannot answer forge-march; running the OCaml audit"
                 | _ -> ());
                Cmd_audit.run ~record_mode:r ~inferred ~allow_unanalyzable ()
            end
    in
    match result with
    | Ok code -> exit code
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "audit"
           ~doc:"Audit dependency capabilities or inspect a published release"
           ~man:[
             `S Manpage.s_description;
             `P "Every March package declares the capabilities it needs, and the \
                 compiler enforces those declarations — so the authority a \
                 dependency holds is readable from its source rather than \
                 guessed at.";
             `P "$(b,forge audit) extracts the capability set of every transitive \
                 dependency and compares it against the baseline in \
                 $(b,forge.caps.lock). It exits non-zero when a dependency asks \
                 for a capability it did not previously hold, so CI can gate a \
                 dependency update on it.";
             `P "A dependency that stops asking for a capability is reported but \
                 does not fail the audit.";
             `S "INFERRED MODE";
             `P "$(b,--inferred) runs $(b,march caps) over each dependency. It \
                 first checks that the toolchain's $(b,march) supports \
                 $(b,caps) (march 0.3.0 or later) and fails with the \
                 toolchain's path and version if it does not, rather than \
                 reporting every dependency as not analyzable.";
             `P "Each dependency's inferred set is cached under \
                 $(b,.forge/audit-cache/), keyed on the dependency's files, \
                 the files on its lib path, and the compiler, so a repeat \
                 audit re-analyzes only what changed. Only successful \
                 analyses are cached.";
             `P "A dependency that does not typecheck cannot be analyzed and \
                 fails the audit unless $(b,--allow-unanalyzable) is given.";
             `S "TYPICAL USE";
             `P "forge audit --record   # accept the current set, commit forge.caps.lock";
             `P "forge audit            # in CI: fail if a dependency gained authority";
             `P "forge audit --why IO.Network   # who holds it, and by which dependency paths";
             `P "forge audit --narrow   # the smallest grant each dependency can work with";
             `P "forge audit --narrow --apply   # write those grants, and narrow your own needs lines";
             `S "PUBLISHED RELEASES";
             `P "forge audit --release example@1.2.0 --against 1.1.0 --code-diff";
             `P "Release audits report declared and publisher-inferred authority, where available, and check changes in dependency requirements. They can run outside a project and never execute package code. Code diffs compare the verified published source archives.";
             `S "LAW COVERAGE";
             `P "$(b,forge audit --laws) lists, for each of the package's own \
                 source files, its pure functions by whether an admitted \
                 $(b,@[lemma]) covers them: a to-do list of the functions \
                 worth writing laws for. $(b,--strength) adds, for each \
                 covered function, the body edits its laws still accept.";
           ])
    Term.(const run $ record $ inferred $ allow_unanalyzable $ laws $ strength $ why $ explain $ narrow $ apply $ paths
          $ release $ against $ verify_download $ code_diff $ json $ registry $ insecure)

(* --------------------------------------------------------- forge ffi -------- *)

let ffi_gen_c_cmd =
  let file =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"FILE.march" ~doc:"March file containing the extern block(s).")
  in
  let out =
    Arg.(value & opt (some string) None &
         info ["o"; "output"] ~docv:"OUT.c" ~doc:"Write the C skeleton here (default: stdout).")
  in
  let run f o =
    match Cmd_ffi.run ~file:f ~out:o with
    | Ok () -> ()
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "gen-c"
           ~doc:"Generate a C shim skeleton from a March extern block")
    Term.(const run $ file $ out)

let ffi_add_rust_cmd =
  let name =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"NAME" ~doc:"Crate name for the Rust binding.")
  in
  let dir =
    Arg.(value & opt string "native" &
         info ["dir"] ~docv:"DIR" ~doc:"Parent directory for the crate (default: native).")
  in
  let march_path =
    Arg.(value & opt string "PATH/TO/march" &
         info ["march-path"] ~docv:"PATH"
           ~doc:"Path to the `march` runtime crate (rust/march in the compiler repo).")
  in
  let run n d mp =
    match Cmd_ffi.add_rust ~name:n ~dir:d ~march_path:mp with
    | Ok () -> ()
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "add-rust"
           ~doc:"Scaffold a Rust binding crate that uses the `march` crate")
    Term.(const run $ name $ dir $ march_path)

let ffi_cmd =
  Cmd.group (Cmd.info "ffi" ~doc:"FFI binding tooling")
    [ffi_gen_c_cmd; ffi_add_rust_cmd]

(* ---------------------------------------------------------- forge deploy hot *)

let deploy_hot_cmd =
  let output =
    Arg.(value & opt string "" &
         info ["o"; "output"] ~docv:"PATH"
           ~doc:"Output path prefix for the .so and manifest (default: .march/<name>_hot)")
  in
  let so =
    Arg.(value & opt string "" &
         info ["so"] ~docv:"FILE.so"
           ~doc:"Use a pre-built .so instead of rebuilding (manifest is <FILE.so>.hcr_manifest). \
                 Useful when the target host differs from the build host (e.g. cross-compiled via Docker).")
  in
  let target =
    Arg.(value & opt (some string) None & info ["target"] ~docv:"TARGET"
           ~doc:"Cross-compilation target (for example linux/amd64).")
  in
  let module_prefix =
    Arg.(value & opt (some string) None & info ["module-prefix"] ~docv:"PREFIX"
           ~doc:"Hot-reload module prefix; must match the running baseline.")
  in
  let env_name =
    Arg.(value & opt string "" &
         info ["env"] ~docv:"NAME"
           ~doc:"Deploy to the named [[hot-reload.env]] group in forge.toml.")
  in
  let canary =
    Arg.(value & opt int 0 &
         info ["canary"] ~docv:"N"
           ~doc:"Deploy to the first N servers as canary, health-check, then roll out to the rest.")
  in
  let timeout =
    Arg.(value & opt int 30000 &
         info ["timeout"] ~docv:"MS"
           ~doc:"Canary health-check window in milliseconds (default: 30000).")
  in
  let grant_cap =
    Arg.(value & opt_all string [] &
         info ["grant-cap"] ~docv:"CAP"
           ~doc:"Authorize a specific capability widening (repeatable). Each occurrence \
                 permits one capability (or anything it subsumes) that the running \
                 version did not previously hold: a changed function's caps, a role's \
                 closure, or a topology pool's derived caps (for every pool that widens \
                 to it).")
  in
  let no_cap_gate =
    Arg.(value & flag &
         info ["no-cap-gate"]
           ~doc:"Escape hatch (Phase 5C Part C): force the legacy ACTIVATE3 protocol, \
                 skipping cap_root/capability admission entirely. Use this to deploy \
                 against a server that predates capability admission, or to \
                 deliberately bypass the gate.")
  in
  let old_schemas =
    Arg.(value & opt string "" & info ["old-schemas"] ~docv:"PATH"
      ~doc:"Explicit running schema baseline for servers without SCHEMAS reporting.")
  in
  let no_new_slots =
    Arg.(value & flag &
         info ["no-new-slots"]
           ~doc:"Do not register functions that are new since a server's last restart: \
                 each ships inside its running callers, which are redeployed with it (the \
                 behaviour before HCR ABI 6). Without it, a new slot function the patch \
                 declares gets its own dispatch slot at deploy.")
  in
  let accept_unproved =
    Arg.(value & opt_all string [] &
         info ["accept-unproved"] ~docv:"ACTOR.LAW"
           ~doc:"Deploy even though this migration law was not proved (repeatable, or \
                 comma-separated): $(b,Counter.state) for an actor's state contract, \
                 $(b,Counter.Inc) for a handler's parameter refinements, or $(b,Counter) \
                 for all of an actor's laws. A counterexample still refuses the deploy.")
  in
  let drop =
    Arg.(value & opt_all string [] &
         info ["drop"] ~docv:"ACTOR.FIELD"
           ~doc:"Let the derived state migration discard this removed state field \
                 (repeatable, or comma-separated): $(b,Counter.history). Without it, a \
                 removed field nothing reads refuses the deploy. Built into the patch's \
                 signed schemas, so the server's audit log records it; a $(b,--drop) the \
                 build does not use aborts the deploy.")
  in
  let run o s target prefix e c t grant_caps no_cap_gate old_schemas accept_unproved drop no_new_slots =
    let new_slots = not no_new_slots in
    let accept_unproved =
      List.concat_map (fun a -> List.filter (( <> ) "") (String.split_on_char ',' a))
        accept_unproved in
    let drop = List.concat_map (fun a -> List.filter (( <> ) "") (String.split_on_char ',' a)) drop in
    (* D26: a topology app's derived pool caps go through the same gate. *)
    let pool_gate proj ~env = Pool_caps.deploy_gate ~proj ~env ~grant_caps () in
    let result =
      if e = "" && c = 0 then
        (* Single-server fast path (backward compat) *)
        Cmd_deploy_hot.deploy ~output:o ~so:s ~old_schemas ~grant_caps ~no_cap_gate ~pool_gate
          ~accept_unproved ~drop ?target ?module_prefix:prefix ~new_slots ()
      else
        Cmd_deploy_hot.deploy_env ~output:o ~so:s ~old_schemas ~env:e ~canary:c ~timeout_ms:t
          ~grant_caps ~no_cap_gate ~pool_gate ~accept_unproved ~drop ?target
          ?module_prefix:prefix ~new_slots ()
    in
    match result with
    | Ok () -> ()
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "hot"
           ~doc:"Build and hot-deploy changed functions to a running server (or fleet)")
  Term.(const run $ output $ so $ target $ module_prefix $ env_name $ canary $ timeout $ grant_cap $ no_cap_gate $ old_schemas $ accept_unproved $ drop $ no_new_slots)

let deploy_term =
  let env_arg =
    Arg.(value & opt (some string) None & info ["env"] ~docv:"NAME"
           ~doc:"The environment: the $(b,topology.NAME.toml) overlay, whose $(b,[backend] kind = \"ssh\") \
                 hosts are deployed to.")
  in
  let plan =
    Arg.(value & flag & info ["plan"]
           ~doc:"Print what the deploy would do, per pool and build (what changed, the mechanism and why, \
                 order and splits, drains, what may be lost, authority and derived values), and change nothing.")
  in
  let grant_cap =
    Arg.(value & opt_all string [] & info ["grant-cap"] ~docv:"CAP"
           ~doc:"Authorize a capability widening (repeatable), as for $(b,forge deploy hot).")
  in
  let yes = Arg.(value & flag & info ["yes"; "y"] ~doc:"Deploy without asking for confirmation.") in
  let canary =
    Arg.(value & opt int 0 & info ["canary"] ~docv:"N"
           ~doc:"Hot-patched pools: patch N hosts first, watch them answer PING for $(b,--timeout), then the rest.")
  in
  let timeout =
    Arg.(value & opt int 30000 & info ["timeout"] ~docv:"MS" ~doc:"The canary window in milliseconds (default: 30000).")
  in
  let compact =
    Arg.(value & flag & info ["compact"]
           ~doc:"Rebuild each build's base image from the current version and restart its hosts onto it, \
                 clearing their persisted patch stacks (also automatic when a node's stack is longer than \
                 forge.toml's [hot-reload] compact_after).")
  in
  let via =
    Arg.(value & opt (enum [ ("auto", `Auto); ("cluster", `Cluster); ("ssh", `Ssh) ]) `Auto & info ["via"] ~docv:"BACKEND"
           ~doc:"How to reach the nodes: $(b,cluster) sends one signed release to the in-cluster control plane and \
                 follows it (restart-class steps still go over ssh); $(b,ssh) deploys host by host over ssh, the \
                 break-glass path on a cluster that runs the control plane; $(b,auto) (the default) is $(b,cluster) \
                 when the topology has a [control] section, else $(b,ssh). FORGE_CONTROL_ENDPOINTS=host:port,... \
                 overrides where the control API is reached.")
  in
  let status =
    Arg.(value & flag & info ["status"]
           ~doc:"Cluster backend: show the leader's view of the newest release (its state, the step it is on, each \
                 node's report) and change nothing.")
  in
  let audit =
    Arg.(value & opt ~vopt:(Some 0) (some int) None & info ["audit"] ~docv:"N"
           ~doc:"Cluster backend: show the leader's audit log (every release offered, accepted or refused, every \
                 step ordered and answered), the last N lines, or all of it; change nothing.")
  in
  let follow =
    Arg.(value & opt float 1800. & info ["follow"] ~docv:"SECONDS"
           ~doc:"Cluster backend: how long to follow a release before handing it back to the leader \
                 (default: 1800; the release keeps going, and $(b,--status) shows it).")
  in
  let no_new_slots =
    Arg.(value & flag & info ["no-new-slots"]
           ~doc:"Hot-patched pools: do not register functions that are new since a node's last restart; each \
                 ships inside its running callers (as for $(b,forge deploy hot --no-new-slots)).")
  in
  let run env plan grant_caps yes canary timeout compact via status audit follow no_new_slots =
    let fail m = Printf.eprintf "error: %s\n%!" m; exit 1 in
    match Project.load () with
    | Error m -> fail m
    | Ok proj ->
      if status then
        (match Cmd_deploy.status_text ~proj ~env with Ok t -> print_string t | Error m -> fail m)
      else match audit with
        | Some n -> (match Cmd_deploy.audit_text ~proj ~env ~n with Ok t -> print_string t | Error m -> fail m)
        | None ->
          let opts = { Cmd_deploy.default_opts with yes; grant_caps; canary; timeout_ms = timeout; compact; follow_s = follow;
                                                      new_slots = not no_new_slots } in
          if plan then
            match Cmd_deploy.plan_only ~via ~opts ~proj ~env ~grant_caps ~compact () with
            | Ok text -> print_string text
            | Error m -> fail m
          else
            match Cmd_deploy.run ~via ~proj ~env ~opts () with
            | Ok msg -> print_endline msg
            | Error m -> fail m
  in
  Term.(const run $ env_arg $ plan $ grant_cap $ yes $ canary $ timeout $ compact $ via $ status $ audit $ follow $ no_new_slots)

let deploy_cmd =
  Cmd.group ~default:deploy_term
    (Cmd.info "deploy"
       ~doc:"Deploy a topology app to an environment, choosing per pool between a hot \
             patch, a hot patch with migration or a protocol drain, a restart, and a topology push \
             ($(b,--plan) shows the choice): over ssh, or as one signed release through the in-cluster \
             control plane when the topology has a [control] section; or, with $(b,hot), hot-deploy \
             changed functions to a [hot-reload] server or fleet")
    [deploy_hot_cmd]

(* ---------------------------------------------------------- forge observe *)

(* ------------------------------------------------- forge shell / forge rpc *)

let shell_target_args =
  let socket =
    Arg.(value & opt (some string) None & info ["socket"] ~docv:"PATH"
           ~doc:"The node's reload socket on this machine (its shell socket is PATH.shell), \
                 instead of the forge.toml [hot-reload] host.")
  in
  let env_name =
    Arg.(value & opt string "" & info ["env"] ~docv:"NAME"
           ~doc:"The [[hot-reload.env]] entry to attach to (when forge.toml lists several hosts).")
  in
  let timeout_ms =
    Arg.(value & opt int 10_000 & info ["timeout-ms"] ~docv:"MS"
           ~doc:"How long each input may run on the node (default 10000, max 30000).")
  in
  let force =
    Arg.(value & flag & info ["force"]
           ~doc:"Run an input that reaches declarations differing from the node's build, \
                 when it is read-only (no capability beyond IO.Console, IO.Clock, IO.Random \
                 and IO.FileRead; no send, spawn, kill, call or register; no Actor.Debug). \
                 Never when a type it reaches differs. The input runs this checkout's \
                 code, prints a warning naming the differences, marks the session [skew], \
                 and is audited on the node with skew:1.")
  in
  (socket, env_name, timeout_ms, force)

let shell_cmd =
  let socket, env_name, timeout_ms, force = shell_target_args in
  let run socket env timeout_ms force = exit (Cmd_shell.shell ~socket ~env ~timeout_ms ~force ()) in
  Cmd.v (Cmd.info "shell"
           ~doc:"A remote shell on a running node: each input is compiled against this project, \
                 signed with the deploy key, and run on the node (a --hot-reload --signing-pubkey \
                 build whose MARCH_SHELL_POLICY lists the capabilities inputs may use). A deploy \
                 ends the session.")
    Term.(const run $ socket $ env_name $ timeout_ms $ force)

let rpc_cmd =
  let socket, env_name, timeout_ms, force = shell_target_args in
  let expr = Arg.(required & pos 0 (some string) None & info [] ~docv:"EXPR"
                    ~doc:"One input, as typed at $(b,forge shell).") in
  let run socket env timeout_ms force expr = exit (Cmd_shell.rpc ~socket ~env ~timeout_ms ~force expr) in
  Cmd.v (Cmd.info "rpc"
           ~doc:"Run one input on a running node and print its result (see $(b,forge shell)); \
                 exit 1 if it did not run.")
    Term.(const run $ socket $ env_name $ timeout_ms $ force $ expr)

let observe_cmd =
  let words =
    Arg.(value & pos_all string [] & info [] ~docv:"REQUEST"
           ~doc:"The request: a verb and its arguments (e.g. $(b,ACTORS mbox 20), $(b,ACTOR 42), \
                 $(b,TREE), $(b,HELP)). Default: $(b,SNAPSHOT).")
  in
  let sections =
    Arg.(value & opt_all string [] & info ["section"] ~docv:"S"
           ~doc:"Ask for $(b,SNAPSHOT) of just this section (repeatable): actors, tree, names, \
                 sched, mem, epochs, crashes.")
  in
  let json =
    Arg.(value & flag & info ["json"]
           ~doc:"Print each reply envelope as one line of JSON (default: indented).")
  in
  let socket =
    Arg.(value & opt (some string) None & info ["socket"] ~docv:"PATH"
           ~doc:"A local observe socket (the program's MARCH_OBSERVE_SOCKET) instead of the \
                 forge.toml hosts.")
  in
  let env_name =
    Arg.(value & opt string "" & info ["env"] ~docv:"NAME"
           ~doc:"Only the [[hot-reload.env]] entries named NAME (default: every host in forge.toml).")
  in
  let state =
    Arg.(value & opt (some int) None & info ["state"] ~docv:"PID"
           ~doc:"Ask for actor PID's state, as $(b,Actor.inspect_state) renders it: the signed \
                 debug verb $(b,STATE), signed with ~/.march/ed25519_secret.key. The node must be \
                 a $(b,--hot-reload --signing-pubkey) build that lists STATE in its \
                 MARCH_DEBUG_POLICY file.")
  in
  let crashes_full =
    Arg.(value & flag & info ["crashes-full"]
           ~doc:"Ask for the recent crashes with their messages: the signed debug verb \
                 $(b,CRASHES_FULL) (see $(b,--state)).")
  in
  let n =
    Arg.(value & opt (some int) None & info ["n"; "count"] ~docv:"N"
           ~doc:"With $(b,--crashes-full): how many crashes (default 20, max 256).")
  in
  let timeout_ms =
    Arg.(value & opt int 1000 & info ["timeout-ms"] ~docv:"MS"
           ~doc:"With $(b,--state): how long the actor has to answer (default 1000, max 8000; \
                 forge waits at most 10 s for the reply).")
  in
  let trace_start =
    Arg.(value & opt (some string) None & info ["trace-start"] ~docv:"FNS"
           ~doc:"Start a bounded trace (R8): the comma-separated boundary \
                 function names FNS of a $(b,--hot-reload) build ($(b,-) for none, with \
                 $(b,--events)). A limit is required: \
                 $(b,--max-events) N (stops itself after exactly N events) or $(b,--rate) \
                 N/SECS. Events carry the caller's pid, the function, the code epoch and the \
                 time, never arguments. The signed debug verb $(b,TRACE_START); the session \
                 ends by itself after 10 minutes, or 1 minute without a drain.")
  in
  let max_events =
    Arg.(value & opt (some int) None & info ["max-events"] ~docv:"N"
           ~doc:"With $(b,--trace-start): stop after exactly N events (1..65536).")
  in
  let rate =
    Arg.(value & opt (some string) None & info ["rate"] ~docv:"N/SECS"
           ~doc:"With $(b,--trace-start): keep at most N events per SECS seconds and count the rest as dropped.")
  in
  let trace_events =
    Arg.(value & opt (some string) None & info ["events"] ~docv:"KINDS"
           ~doc:"With $(b,--trace-start): also record actor events of these kinds (comma-separated: \
                 sent, received, spawned, exited, dropped) for the actors named by $(b,--pids), which \
                 is required with it. Events carry pids, a message's constructor tag, a reason and \
                 the time, never a message's contents. Boundary functions are then optional: give \
                 $(b,-) as FNS for none.")
  in
  let trace_pids =
    Arg.(value & opt (some string) None & info ["pids"] ~docv:"PIDS"
           ~doc:"With $(b,--events): the one to eight live actors to watch, as comma-separated pid \
                 numbers (what $(b,forge observe) panels and $(b,pid_to_int) show). An event is \
                 kept when its pid or its peer is one of them. There is no all-actors form.")
  in
  let trace_drain =
    Arg.(value & opt (some int) None & info ["trace-drain"] ~docv:"SESSION"
           ~doc:"Take the events a trace session has recorded so far ($(b,TRACE_DRAIN)).")
  in
  let trace_stop =
    Arg.(value & opt (some int) None & info ["trace-stop"] ~docv:"SESSION"
           ~doc:"Stop and free a trace session ($(b,TRACE_STOP)).")
  in
  let dump =
    Arg.(value & opt (some string) None & info ["dump"; "from-dump"] ~docv:"FILE"
           ~doc:"Read a crash dump (written by a node started with MARCH_CRASH_DUMP=FILE when it \
                 panicked) instead of asking a node: the same panels, with the live-only ones \
                 greyed. On a terminal the interactive view; with $(b,--panel) one panel as \
                 text, with $(b,--json) the dump's snapshot, otherwise every panel as text.")
  in
  let panel =
    Arg.(value & opt (some string) None & info ["panel"] ~docv:"NAME"
           ~doc:"Print one panel as text and exit (system, load, actors, actor, supervision, \
                 names, epochs, cluster, crashes); for a live node and for $(b,--dump).")
  in
  let sort =
    Arg.(value & opt string "mbox" & info ["sort"] ~docv:"ATTR"
           ~doc:"With $(b,--panel actors): rank by mbox (default), stack, crashes, slices, \
                 msgs_in or msgs_out.")
  in
  let pid =
    Arg.(value & opt (some int) None & info ["pid"] ~docv:"PID"
           ~doc:"With $(b,--panel actor): the actor to show.")
  in
  let tui =
    Arg.(value & flag & info ["tui"]
           ~doc:"Open the interactive view (the default when stdout is a terminal and no request \
                 or $(b,--json) is given): panels for System, Load, Actors, Actor, Supervision, \
                 Names, Epochs, Cluster and Crashes, fed by a $(b,WATCH) stream. Keys: q quit, \
                 1-9 or Tab switch panel, arrows and PgUp/PgDn select, Enter open the actor, \
                 s sort, n next node, r refresh.")
  in
  let interval =
    Arg.(value & opt int 1000 & info ["interval"] ~docv:"MS"
           ~doc:"The interactive view's refresh period (default 1000, at least 250).")
  in
  let run words sections json socket env state crashes_full n timeout_ms
      trace_start max_events rate trace_events trace_pids trace_drain trace_stop
      dump panel sort pid tui interval =
    let limit = match max_events, rate with
      | Some n, None -> Ok (Some (Cmd_observe.Max_events n))
      | None, Some r ->
        (match String.split_on_char '/' r with
         | [ a; b ] ->
           (match int_of_string_opt a, int_of_string_opt b with
            | Some a, Some b -> Ok (Some (Cmd_observe.Rate (a, b)))
            | _ -> Error "observe: --rate wants N/SECS, e.g. 100/1")
         | _ -> Error "observe: --rate wants N/SECS, e.g. 100/1")
      | None, None -> Ok None
      | Some _, Some _ -> Error "observe: give --max-events or --rate, not both" in
    let events = match trace_events with
      | None -> [] | Some e -> List.filter (fun k -> k <> "") (String.split_on_char ',' e) in
    let pids_parsed = match trace_pids with
      | None -> Ok []
      | Some p ->
        let parts = List.filter (fun k -> k <> "") (String.split_on_char ',' p) in
        let ns = List.filter_map int_of_string_opt parts in
        if List.length ns <> List.length parts || parts = [] then
          Error "observe: --pids wants comma-separated pid numbers, e.g. 12,40"
        else Ok ns in
    let pids = match pids_parsed with Ok ns -> ns | Error _ -> [] in
    let limit = match limit, pids_parsed with
      | Error m, _ | _, Error m -> Error m
      | Ok _, Ok _ when trace_start = None && (trace_events <> None || trace_pids <> None) ->
        Error "observe: --events and --pids go with --trace-start"
      | l, Ok _ -> l in
    let picked = List.filter_map Fun.id [
        Option.map (fun pid -> Cmd_observe.State { pid; timeout_ms }) state;
        (if crashes_full then Some (Cmd_observe.Crashes_full n) else None);
        (match trace_start, limit with
         | Some fns, Ok (Some limit) -> Some (Cmd_observe.Trace_start { fns; limit; ring = None; events; pids })
         | _ -> None);
        Option.map (fun session -> Cmd_observe.Trace_drain { session; max = n }) trace_drain;
        Option.map (fun s -> Cmd_observe.Trace_stop s) trace_stop ] in
    let debug = match picked, trace_start, limit with
      | _, _, Error m -> Error m
      | _, Some _, Ok None -> Error "observe: --trace-start needs a limit: --max-events N or --rate N/SECS"
      | [], _, _ -> Ok Cmd_observe.No_debug
      | [ d ], _, _ -> Ok d
      | _ -> Error "observe: give one of --state, --crashes-full, --trace-start, --trace-drain, --trace-stop" in
    let plain = words = [] && sections = [] && picked = [] && trace_start = None in
    match debug with
    | Error m -> handle (Error m)
    | Ok debug ->
      match dump, panel with
      | Some file, _ when plain -> handle (Cmd_observe_view.run_dump ~file ~panel ~sort ~json)
      | Some _, _ -> handle (Error "observe: --dump reads a file: give it alone, or with --panel/--json")
      | None, Some name when plain && not json ->
        handle (Cmd_observe_view.run_panel ~socket ~env ~panel:name ~sort ~pid)
      | None, _ when plain && not json && (tui || Observe_tui_live.interactive ()) ->
        handle (Cmd_observe_view.run_live ~socket ~env ~interval_ms:interval
                  ~panel:(Option.value panel ~default:"system"))
      | None, _ -> handle (Cmd_observe.run ~debug ~socket ~env ~json ~words ~sections ())
  in
  Cmd.v (Cmd.info "observe"
           ~doc:"Ask a running node what it is doing: its actors, supervision tree, names, \
                 schedulers, memory and code epochs, from the node's read-only observe socket \
                 (an interactive view on a terminal, JSON otherwise); read a crash dump with \
                 $(b,--dump); with $(b,--state), $(b,--crashes-full) or $(b,--trace-start), a \
                 signed debug request")
    Term.(const run $ words $ sections $ json $ socket $ env_name $ state $ crashes_full $ n $ timeout_ms
          $ trace_start $ max_events $ rate $ trace_events $ trace_pids $ trace_drain $ trace_stop
          $ dump $ panel $ sort $ pid $ tui $ interval)

let top_cmd =
  let sort =
    Arg.(value & opt string "mbox" & info ["sort"] ~docv:"ATTR"
           ~doc:"Rank by mbox (default), stack (committed machine-stack bytes), crashes, slices, \
                 msgs_in or msgs_out; the last three rank the change over $(b,--window).")
  in
  let n = Arg.(value & opt int 20 & info ["n"; "count"] ~docv:"N" ~doc:"Rows to show (default 20).") in
  let window =
    Arg.(value & opt int 1000 & info ["window"] ~docv:"MS"
           ~doc:"Window for the rate sorts, and their refresh (default 1000).")
  in
  let once = Arg.(value & flag & info ["once"] ~doc:"Print one frame and exit (for scripts).") in
  let json =
    Arg.(value & flag & info ["json"]
           ~doc:"Print the node's TOP reply as one JSON line and exit (every row carries its \
                 supervision: link, parent, parent_type, supervisor policy).")
  in
  let socket =
    Arg.(value & opt (some string) None & info ["socket"] ~docv:"PATH"
           ~doc:"A local observe socket instead of the first forge.toml host.")
  in
  let env_name =
    Arg.(value & opt string "" & info ["env"] ~docv:"NAME"
           ~doc:"The [[hot-reload.env]] entry to watch (the first one named NAME).")
  in
  let run sort n window once json socket env_name =
    handle (Cmd_observe.run_top ~socket ~env:env_name ~sort ~n ~window_ms:window ~once ~json ())
  in
  Cmd.v (Cmd.info "top"
           ~doc:"Watch a running node's biggest or busiest actors with their supervision: mailbox \
                 depth, stack, crashes, or message and dispatch rates, refreshed in place \
                 ($(b,--once) for one table)")
    Term.(const run $ sort $ n $ window $ once $ json $ socket $ env_name)

let status_cmd =
  let json = Arg.(value & flag & info ["json"] ~doc:"One JSON document instead of text.") in
  let socket =
    Arg.(value & opt (some string) None & info ["socket"] ~docv:"PATH"
           ~doc:"A local observe socket instead of the project's nodes.")
  in
  let env_name =
    Arg.(value & opt string "" & info ["env"] ~docv:"NAME"
           ~doc:"The environment: the topology.NAME.toml overlay, or the [[hot-reload.env]] entries named NAME.")
  in
  let run json socket env_name =
    handle (Cmd_observe.run_status ~socket ~env:env_name ~json ())
  in
  Cmd.v (Cmd.info "status"
           ~doc:"Each node at a glance: with a topology, its report (alive, versions, drift) and \
                 then actors, queued messages, memory, scheduler load, crashes in the last hour \
                 and the deepest mailbox, from each node's observe socket")
    Term.(const run $ json $ socket $ env_name)

let diagnose_cmd =
  let window =
    Arg.(value & opt int 1000 & info ["window"] ~docv:"MS"
           ~doc:"Take the two snapshots this many milliseconds apart (default 1000).")
  in
  let dump =
    Arg.(value & opt (some string) None & info ["dump"] ~docv:"FILE"
           ~doc:"Also write the two raw snapshots to FILE (the diagnose fixture format).")
  in
  let json = Arg.(value & flag & info ["json"] ~doc:"Print each envelope on one line.") in
  let socket =
    Arg.(value & opt (some string) None & info ["socket"] ~docv:"PATH"
           ~doc:"A local observe socket instead of the forge.toml hosts.")
  in
  let env_name =
    Arg.(value & opt string "" & info ["env"] ~docv:"NAME"
           ~doc:"Only the [[hot-reload.env]] entries named NAME.")
  in
  let from_dump =
    Arg.(value & opt (some string) None & info ["from-dump"] ~docv:"FILE"
           ~doc:"Check a crash dump (MARCH_CRASH_DUMP=FILE) instead of a live node: one snapshot, \
                 so the checks that compare two (growth, climb) find nothing; crash loops, \
                 over-limit mailboxes, saturated schedulers and stuck epochs are still found. \
                 (A different thing from $(b,--dump), which writes snapshots out.)")
  in
  let run window dump json socket env_name from_dump =
    match from_dump with
    | Some file -> exit (Cmd_observe_view.run_diagnose_dump ~file ~json)
    | None -> exit (Cmd_observe.run_diagnose ~socket ~env:env_name ~json ~window_ms:window ~dump ())
  in
  Cmd.v (Cmd.info "diagnose"
           ~doc:"Check a running node for known trouble (growing mailboxes, saturated schedulers, \
                 crash loops, heap climbing, stuck epochs) over a window; exit 0 nothing found, \
                 1 warnings, 2 critical, 3 unreachable"
           ~exits:Cmd.Exit.defaults)
    Term.(const run $ window $ dump $ json $ socket $ env_name $ from_dump)

(* -------------------------------------------------------- forge hot-reload *)

let hot_reload_keygen_cmd =
  let rotate =
    Arg.(value & flag & info ["rotate"] ~doc:"Generate a versioned rotation keypair")
  in
  let run r =
    if r then Cmd_hot_reload.run_keygen_rotate ()
    else Cmd_hot_reload.run_keygen ()
  in
  Cmd.v (Cmd.info "keygen"
           ~doc:"Generate an ed25519 keypair for forge deploy hot signing (--rotate for key rotation)")
    Term.(const run $ rotate)

let hot_reload_show_pubkey_cmd =
  Cmd.v (Cmd.info "show-pubkey"
           ~doc:"Print the public key from the saved ed25519 secret key")
    Term.(const Cmd_hot_reload.run_show_pubkey $ const ())

let hot_reload_use_key_cmd =
  let path =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"KEY_FILE" ~doc:"Path to the versioned secret key file to activate")
  in
  Cmd.v (Cmd.info "use-key"
           ~doc:"Switch forge deploy hot to sign with a different key file")
    Term.(const Cmd_hot_reload.run_use_key $ path)

let hot_reload_init_cmd =
  let lookback =
    Arg.(value & opt int 90 & info ["lookback"] ~docv:"DAYS"
           ~doc:"Number of days of git history to analyse (default: 90)")
  in
  let threshold =
    Arg.(value & opt int 3 & info ["threshold"] ~docv:"N"
           ~doc:"Files with fewer than N commits are candidates for exclusion (default: 3)")
  in
  Cmd.v (Cmd.info "init"
           ~doc:"Analyse git history and suggest hot-reload exclude list for forge.toml")
    Term.(const (fun lb thr -> Cmd_hot_reload.run_init ~lookback_days:lb ~threshold:thr ())
          $ lookback $ threshold)

let hot_reload_status_cmd =
  let env_name =
    Arg.(value & opt string "" &
         info ["env"] ~docv:"NAME"
           ~doc:"Query only the named [[hot-reload.env]] group (default: all).")
  in
  Cmd.v (Cmd.info "status"
           ~doc:"Show version + epoch status across all registered hot-reload functions")
    Term.(const (fun e ->
      March_program.run_or ("hot-reload" :: "status" :: (if e = "" then [] else [ "--env"; e ])) @@ fun () ->
      match Cmd_deploy_hot.run_status ~env:e () with
      | Ok () -> ()
      | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1) $ env_name)

let hot_reload_migrate_msg_stub_cmd =
  let actor = Arg.(required & pos 0 (some string) None &
                   info [] ~docv:"ACTOR" ~doc:"The actor whose message type changed") in
  let old_p = Arg.(value & opt (some string) None & info ["old"] ~docv:"PATH"
                     ~doc:"The running version's .schemas.json (default: the last deploy's .prev)") in
  let new_p = Arg.(value & opt (some string) None & info ["new"] ~docv:"PATH"
                     ~doc:"The new build's .schemas.json: kept handlers map to themselves, removed or changed ones to None") in
  Cmd.v (Cmd.info "migrate-msg-stub"
           ~doc:"Write an <actor>_migrate_msg stub from the running version's handler signatures")
    Term.(const (fun a o n ->
      match Cmd_deploy_hot.run_migrate_msg_stub ~actor:a ?old_path:o ?new_path:n () with
      | Ok path -> Printf.printf "wrote %s\n%!" path
      | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1) $ actor $ old_p $ new_p)

let hot_reload_check_cmd =
  Cmd.v (Cmd.info "check"
           ~doc:"Print what this build establishes for each actor and protocol \
                 (proved, violated, not proved, not checked, checked (compiler), assumed), \
                 checked against the last deploy's schema when there is one")
    Term.(const (fun () ->
      match Cmd_deploy_hot.run_check () with
      | Ok 0 -> ()
      | Ok n -> exit n
      | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1) $ const ())

let hot_reload_cmd =
  Cmd.group (Cmd.info "hot-reload" ~doc:"Hot code reload key management and status")
    [ hot_reload_keygen_cmd; hot_reload_show_pubkey_cmd; hot_reload_use_key_cmd;
      hot_reload_init_cmd; hot_reload_status_cmd; hot_reload_migrate_msg_stub_cmd;
      hot_reload_check_cmd ]

(* ----------------------------------------------------------- forge cluster *)

let cluster_trust_domain =
  Arg.(value & opt string "cluster.local" & info ["trust-domain"] ~docv:"DOMAIN"
         ~doc:"SPIFFE-style trust domain for node and issuer URIs (default: cluster.local)")

let cluster_pool =
  Arg.(value & opt string "default" & info ["pool"] ~docv:"POOL"
         ~doc:"Pool the node belongs to, the /pool/<POOL>/ segment of its URI (default: default)")

let cluster_operator_key =
  Arg.(value & opt string "operator.key" & info ["operator-key"] ~docv:"PATH"
         ~doc:"The operator secret key file written by `forge cluster keygen` (default: ./operator.key)")

(* --deliver (step 12b): hand what was signed to a running cluster's control
   plane as a release item. *)
let cluster_deliver =
  let eps = Arg.(value & opt (some string) None & info ["deliver"] ~docv:"HOST:PORT,..."
                   ~doc:"Also deliver it to the running cluster through its control plane: a release \
                         carrying it, signed by the deploy key and sent to this control API (any control \
                         candidate's), followed until every node has taken it") in
  let key = Arg.(value & opt (some string) None & info ["deploy-key"] ~docv:"PATH"
                   ~doc:"With --deliver: the deploy signing key (hex or base64; default: forge's own, \
                         `forge hot-reload keygen`)") in
  let env_ = Arg.(value & opt string "default" & info ["env"] ~docv:"ENV"
                   ~doc:"With --deliver: the environment the release names (default: default)") in
  Term.(const (fun e k v -> Option.map (fun e -> { Cmd_cluster.d_endpoints = e; d_deploy_key = k; d_env = v }) e)
        $ eps $ key $ env_)

let cluster_keygen_cmd =
  let out = Arg.(value & opt string "." & info ["out"] ~docv:"DIR" ~doc:"Directory to write operator.key/operator.pub into") in
  let force = Arg.(value & flag & info ["force"] ~doc:"Replace an existing operator.key") in
  Cmd.v (Cmd.info "keygen"
           ~doc:"Generate the cluster OPERATOR ed25519 keypair that signs node certificates (separate from the hot-reload deploy key)")
    Term.(const (fun o f -> Cmd_cluster.cli_keygen ~out_dir:o ~force:f ()) $ out $ force)

let cluster_cert_cmd =
  let name = Arg.(required & pos 0 (some string) None & info [] ~docv:"NODE"
                    ~doc:"The node's name (MARCH_NODE_NAME), the last segment of its URI") in
  let roles = Arg.(value & opt string "" & info ["roles"] ~docv:"LIST"
                     ~doc:"Comma-separated role permissions, each Proto.Role:offer or Proto.Role:initiate") in
  let flags = Arg.(value & opt string "" & info ["flags"] ~docv:"LIST"
                     ~doc:"Comma-separated flags (raw_send)") in
  let agent = Arg.(value & flag & info ["control-agent"]
                     ~doc:"Grant Ctl.Agent:initiate in addition to --roles") in
  let candidate = Arg.(value & flag & info ["control-candidate"]
                         ~doc:"Grant Ctl.Agent:initiate and Ctl.Control:offer in addition to --roles") in
  let days = Arg.(value & opt int 90 & info ["days"] ~docv:"N" ~doc:"Validity in days (default: 90)") in
  let seconds = Arg.(value & opt (some int) None & info ["seconds"] ~docv:"N"
                       ~doc:"Validity in seconds, overriding --days (short-lived certificates, tests)") in
  let node_key = Arg.(value & opt (some string) None & info ["node-key"] ~docv:"PATH"
                        ~doc:"Reuse this node secret key (renewal) instead of generating NODE.key") in
  let out = Arg.(value & opt string "." & info ["out"] ~docv:"DIR" ~doc:"Directory to write NODE.cert/NODE.key into") in
  Cmd.v (Cmd.info "cert" ~doc:"Issue a node certificate signed by the operator key (with --deliver, \
                                also replace it live on the running node: --node-key is then required)")
    Term.(const (fun n r f a c d s td p ok nk o dl ->
      let r = Cmd_cluster.control_roles ~roles:r ~agent:a ~candidate:c in
      match dl with
      | None ->
        Cmd_cluster.cli_cert ~name:n ~roles:r ~flags:f ~days:d ~seconds:s ~trust_domain:td ~pool:p ~operator_key:ok
          ~node_key:nk ~out_dir:o ()
      | Some dl ->
        let deliver cert = Cmd_cluster.deliver_items dl { Control_release.certs = [ (n, cert) ]; revokes = [] } in
        handle_msg (Cmd_cluster.run_cert ~name:n ~roles:r ~flags:f ~days:d ~seconds:s ~trust_domain:td
                      ~pool:p ~operator_key:ok ~node_key:nk ~out_dir:o ~deliver ()))
          $ name $ roles $ flags $ agent $ candidate $ days $ seconds $ cluster_trust_domain $ cluster_pool
          $ cluster_operator_key $ node_key $ out $ cluster_deliver)

let cluster_revoke_cmd =
  let serial = Arg.(value & opt string "" & info ["serial"] ~docv:"SERIAL" ~doc:"Revoke the certificate with this serial") in
  let node = Arg.(value & opt string "" & info ["node"] ~docv:"NODE"
                    ~doc:"Revoke every certificate of this node (a name, or a spiffe:// URI)") in
  Cmd.v (Cmd.info "revoke" ~doc:"Print a signed revocation token for ClusterNode.revoke / MARCH_CLUSTER_REVOCATIONS \
                                  (with --deliver, also revoke it on the running cluster)")
    Term.(const (fun s n td p ok dl ->
      match dl with
      | None -> Cmd_cluster.cli_revoke ~serial:s ~node:n ~trust_domain:td ~pool:p ~operator_key:ok ()
      | Some dl ->
        let deliver tok = Cmd_cluster.deliver_items dl { Control_release.certs = []; revokes = [ tok ] } in
        handle_msg (Cmd_cluster.run_revoke ~serial:s ~node:n ~trust_domain:td ~pool:p ~operator_key:ok ~deliver ()))
          $ serial $ node $ cluster_trust_domain $ cluster_pool $ cluster_operator_key $ cluster_deliver)

let cluster_cmd =
  Cmd.group (Cmd.info "cluster" ~doc:"Cluster certificates: operator keys, node certificates, revocations")
    [ cluster_keygen_cmd; cluster_cert_cmd; cluster_revoke_cmd ]

(* --------------------------------------------------------- forge completions *)


(* ---------------------------------------------------------- forge topology *)

let topology_env =
  Arg.(value & opt (some string) None &
       info ["env"] ~docv:"NAME"
         ~doc:"Merge the $(b,topology.NAME.toml) overlay onto topology.toml.")

(* Load + check, printing every diagnostic; the digest is written when the
   check passes. Shared by check/export/gen so none of them acts on a
   topology the check rejects. *)
let topology_load_checked env =
  match Project.load () with
  | Error m -> Error m
  | Ok proj ->
    let root = proj.Project.root in
    if not (Topology.exists ~root) then
      Error "no topology.toml in the project root"
    else
      match Topology.load ~root ?env () with
      | Error ds ->
        List.iter (fun d -> prerr_endline (Topology.render_diag d)) ds;
        Error (Printf.sprintf "topology check failed (%d error%s)"
                 (List.length ds) (if List.length ds = 1 then "" else "s"))
      | Ok t ->
        let index = Topology.index_project ~root in
        let ds = Topology.check ~index t in
        List.iter (fun d -> prerr_endline (Topology.render_diag d)) ds;
        if Topology.has_errors ds then begin
          let n = List.length (List.filter (fun (d : Topology.diag) -> d.Topology.severity = Topology.Error) ds) in
          Error (Printf.sprintf "topology check failed (%d error%s)" n (if n = 1 then "" else "s"))
        end else begin
          let path = Topology.write_digest ~root t in
          Ok (proj, t, index, path)
        end

(** The compiler's derived pool caps and initiated roles, or [None] with a
    warning saying why (the export then keeps `"caps": null`). *)
let topology_compiler_derived proj =
  match Topology_run.compiler_derived proj with
  | Ok d -> Some d
  | Error m ->
    Printf.eprintf "warning: derived caps unavailable: %s\n%!" m;
    None

(* The March program runs the command (forge/march/cmd_topology.march). When
   the toolchain in use has no `march topology-index`, it writes into the file
   of [--old-file] and the code here does it: a status cannot say so, because
   that of `gen` can be a plugin's. *)
let topology_in_march what env rest =
  let value name = function Some v -> [ name; v ] | None -> [] in
  if March_program.locate () <> None then begin
    let file = Filename.temp_file "forge_topology" ".old" in
    let status = March_program.run ([ "topology"; what; "--old-file"; file ] @ value "--env" env @ rest) in
    let old = (try (Unix.stat file).Unix.st_size > 0 with Unix.Unix_error _ -> false) in
    (try Sys.remove file with Sys_error _ -> ());
    match status with
    | Some status when not old -> exit status
    | _ -> ()
  end

let topology_check_cmd =
  let run env =
    topology_in_march "check" env [];
    match topology_load_checked env with
    | Ok (_, t, _, path) ->
      Printf.printf "topology ok: %d role%s, %d pool%s; digest written to %s\n%!"
        (List.length t.Topology.roles) (if List.length t.Topology.roles = 1 then "" else "s")
        (List.length t.Topology.pools) (if List.length t.Topology.pools = 1 then "" else "s")
        path
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "check"
           ~doc:"Check topology.toml (and an --env overlay) against the project's \
                 sources and write .forge/topology.json")
    Term.(const run $ topology_env)

let topology_export_cmd =
  let json = Arg.(value & flag & info ["json"] ~doc:"Print the export as JSON (the only format today).") in
  let run env _json =
    topology_in_march "export" env [];
    match topology_load_checked env with
    | Ok (proj, t, index, _) ->
      print_endline (Yojson.Safe.pretty_to_string
                       (Topology.export_json ?compiler:(topology_compiler_derived proj) ~index t))
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "export"
           ~doc:"Print the digested topology plus the derived facts (each pool's \
                 initiated roles, the pool connectivity graph, public ports) as JSON")
    Term.(const run $ topology_env $ json)

let topology_gen_cmd =
  let target =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"TARGET"
           ~doc:"A built-in generator (systemd, ufw, do-firewall, compose) or the name \
                 of a $(b,forge-topology-TARGET) executable on PATH, which is fed the \
                 export JSON on stdin.")
  in
  let out =
    Arg.(value & opt (some string) None &
         info ["out"; "o"] ~docv:"DIR"
           ~doc:"Write the generated files under DIR instead of printing them \
                 (built-in generators only).")
  in
  let release_dir =
    Arg.(value & opt (some string) None &
         info ["release-dir"] ~docv:"DIR"
           ~doc:"systemd only: the unit runs $(b,DIR/bin/APP start), the launcher of a \
                 $(b,forge release build) bundle installed at DIR on the host, instead of \
                 /opt/march/APP/APP.")
  in
  let run env target out release_dir =
    let value name = function Some v -> [ name; v ] | None -> [] in
    topology_in_march "gen" env (value "--out" out @ value "--release-dir" release_dir @ [ "--"; target ]);
    match topology_load_checked env with
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
    | Ok (proj, t, index, _) ->
      let json = Topology.export_json ?compiler:(topology_compiler_derived proj) ~index t in
      match Topology.export_of_json json with
      | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
      | Ok ex ->
        match Topology.Gen.builtin ?release_dir ~project:proj.Project.name target ex with
        | Some files -> Topology.Gen.emit ?out files
        | None ->
          match Cli_ext.external_subcommand ~known:Topology.Gen.builtins
                  ~argv1:("topology-" ^ target) ~path_lookup:Topology.Gen.path_lookup with
          | Some exe ->
            let rc = Topology.Gen.run_external exe json in
            if rc <> 0 then exit rc
          | None ->
            Printf.eprintf "error: no generator '%s': not a built-in (%s) and no forge-topology-%s on PATH\n%!"
              target (String.concat ", " Topology.Gen.builtins) target;
            exit 1
  in
  Cmd.v (Cmd.info "gen"
           ~doc:"Generate deployment files from the topology: a built-in target or \
                 a forge-topology-<target> plugin")
    Term.(const run $ topology_env $ target $ out $ release_dir)

let topology_status_cmd =
  let run env =
    match March_program.run ([ "topology"; "status" ] @ match env with Some e -> [ "--env"; e ] | None -> []) with
    | Some 0 -> ()
    | Some n when n <> 3 -> exit n
    | _ ->
    match Project.load () with
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
    | Ok proj ->
      match Reconcile.status_text ?env ~root:proj.Project.root () with
      | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
      | Ok text -> print_string text
  in
  Cmd.v (Cmd.info "status"
           ~doc:"Report each node: alive, the topology it applied, the offers it holds, and, \
                 for a hot-reload build, its code versions, epoch pins, restored patch stack \
                 and its size. Over the local backend (a running $(b,forge run --processes)), \
                 or, when the $(b,--env) overlay says $(b,[backend] kind = \"ssh\"), over ssh, \
                 where each node's running code is also checked against what forge last \
                 deployed there.")
    Term.(const run $ topology_env)

let topology_apply_cmd =
  let run env =
    match Project.load () with
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
    | Ok proj ->
      match Reconcile.apply ?env ~root:proj.Project.root () with
      | Ok report -> print_string report
      | Error m -> Printf.eprintf "%s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "apply"
           ~doc:"One reconciliation pass over the running local cluster ($(b,forge run \
                 --processes)): diff topology.toml (and the $(b,--env) overlay, by default \
                 the one the cluster started with) against what the nodes were given, \
                 push it (the nodes re-read it on SIGHUP and move their own offers: no \
                 code change, no restart), wait until every node has applied it, and \
                 report each node's offers. A change that needs a rebuild and restart \
                 (a new role or pool, a binding, a hook, caps, hosts or labels) is \
                 refused and listed.")
    Term.(const run $ topology_env)

let topology_cmd =
  Cmd.group (Cmd.info "topology"
               ~doc:"The topology file: check, export as JSON, generate deployment files, \
                     status of the running cluster")
    [topology_check_cmd; topology_export_cmd; topology_gen_cmd; topology_status_cmd; topology_apply_cmd]

(* -------------------------------------------------------------- forge host *)

let host_init_cmd =
  let operator_key =
    Arg.(value & opt (some string) None & info ["operator-key"] ~docv:"PATH"
           ~doc:"The operator key (`forge cluster keygen`) that signs each node's certificate. \
                 Default: .forge/cluster/operator.key when it exists; without one the hosts get \
                 a shared cluster secret instead.")
  in
  let trust_domain =
    Arg.(value & opt string "cluster.local" & info ["trust-domain"] ~docv:"DOMAIN"
           ~doc:"Trust domain of the node certificates (certificate mode).")
  in
  let no_firewall =
    Arg.(value & flag & info ["no-firewall"]
           ~doc:"Write each host's ufw rules but do not apply them.")
  in
  let run env operator_key trust_domain no_firewall =
    let opt name = function Some v -> [ name; v ] | None -> [] in
    match
      March_program.run
        (("host-init" :: opt "--env" env) @ opt "--operator-key" operator_key @ [ "--domain"; trust_domain ]
         @ if no_firewall then [ "--no-firewall" ] else [])
    with
    | Some 0 -> ()
    | Some n when n <> 3 -> exit n
    | _ ->
    match Project.load () with
    | Error m -> Printf.eprintf "error: %s\n%!" m; exit 1
    | Ok proj ->
      let opts = { (Host_init.default_opts env) with
                   Host_init.operator_key; trust_domain; firewall = not no_firewall } in
      match Host_init.run ~proj ~opts () with
      | Ok report -> print_string report
      | Error m -> Printf.eprintf "%s\n%!" m; exit 1
  in
  Cmd.v (Cmd.info "init"
           ~doc:"Prepare every host of an ssh topology ($(b,[backend] kind = \"ssh\") in the \
                 $(b,--env) overlay) once, over ssh: the march user and directories, the pool's \
                 systemd unit with this host's environment, the deploy public key, the cluster \
                 secret or node certificate, the node's capability policy, firewall rules and \
                 the topology. Idempotent: a second run changes nothing. Records each host's \
                 target in .forge/hosts/<env>.json for $(b,forge deploy).")
    Term.(const run $ topology_env $ operator_key $ trust_domain $ no_firewall)

let host_cmd =
  Cmd.group (Cmd.info "host" ~doc:"Hosts of an ssh topology: one-time setup")
    [host_init_cmd]

let completions_cmd =
  let shell =
    Arg.(required & pos 0 (some string) None &
         info [] ~docv:"SHELL" ~doc:"Shell to generate completions for: $(b,bash), $(b,zsh), or $(b,fish).")
  in
  let run sh =
    print_string (Cli_ext.completion_script ~shell:sh ~subcommands:known_builtin_names)
  in
  Cmd.v (Cmd.info "completions" ~doc:"Print a shell completion script")
    Term.(const run $ shell)

(* --------------------------------------------------------------------- root *)

(* The current project's own [archive.task.*] entries, if any — separate
   from the registry loop below, since a project is never registered as
   its own installed archive (see find_task's matching fix). *)
let self_man_blocks () =
  match Project.find_forge_toml () with
  | None -> []
  | Some project_root ->
    let self_name =
      try (Project.load_from project_root).Project.name
      with Sys_error _ | Failure _ | Toml.Parse_error _ -> ""
    in
    if self_name = "" then []
    else
      let tasks = Archive_store.list_archive_tasks project_root in
      if tasks = [] then []
      else
        [`S (String.uppercase_ascii self_name ^ " TASKS")]
        @ List.map (fun (cmd, _, doc) ->
            let desc = if doc = "" then " " else doc in
            `I ("$(b,forge " ^ cmd ^ ")", desc)
          ) tasks

let archive_man_blocks () =
  let entries = Archive_store.load_registry () in
  self_man_blocks () @
  List.concat (List.map (fun (name, entry) ->
      let root = match entry.Archive_store.source with
        | Archive_store.Path p -> p
        | _ -> Archive_store.archive_dir name
      in
      let tasks = Archive_store.list_archive_tasks root in
      if tasks = [] then []
      else
        [`S (String.uppercase_ascii name ^ " TASKS")]
        @ List.map (fun (cmd, _, doc) ->
            let desc = if doc = "" then " " else doc in
            `I ("$(b,forge " ^ cmd ^ ")", desc)
          ) tasks
        @ [`P ("See $(b,forge help " ^ name ^ ") for details.")]
    ) entries)

let offline_man_blocks = [
  `S "OFFLINE MODE";
  `P "$(b,--offline) is a global flag, accepted by every command in any \
      position before a bare $(b,--) (e.g. $(b,forge build --offline), \
      $(b,forge --offline deps)). Setting $(b,FORGE_OFFLINE=1) has the same \
      effect; either one turns offline mode on and nothing turns it off.";
  `P "Offline, forge starts no process that talks to the network: no git \
      clone, no registry query (not even the registry-client compile), no \
      toolchain download, no npm install. Git and registry dependencies are \
      resolved only through $(b,forge.lock) to \
      $(b,~/.march/cas/deps/<name>/<commit-or-version>) and re-hashed against \
      the lockfile (a mismatch is an error offline; online builds re-fetch \
      the dependency instead); a missing one is warned about and skipped. \
      $(b,forge deps --offline) reports cached/missing per dependency and \
      exits non-zero if any is missing. $(b,forge add) (registry or remote) \
      and $(b,forge outdated) refuse.";
]

let default_term =
  Term.(const (fun () ->
    match Cmd_build.build ~release:false () with
    | Ok binary -> Printf.printf "built: %s\n%!" binary
    | Error m   -> Printf.eprintf "error: %s\n%!" m; exit 1
  ) $ const ())

let () =
  let cmds =
    [ new_cmd; init_cmd; build_cmd; check_cmd; fix_cmd; run_cmd; compile_cmd; test_cmd; lint_cmd; refine_cmd; refactor_cmd; format_cmd;
      interactive_cmd; i_cmd; clean_cmd; deps_cmd; add_cmd; publish_cmd; retire_cmd; login_cmd; logout_cmd;
      install_cmd; uninstall_cmd; archives_cmd; update_cmd; verify_cmd;
      toolchain_cmd; upgrade_cmd; watch_cmd; bench_cmd; version_cmd; release_cmd;
      licenses_cmd; tree_cmd; outdated_cmd; impact_cmd; why_cmd; search_cmd; notebook_cmd; doc_cmd; phases_cmd; query_cmd; facts_cmd;
      cap_cmd; audit_cmd; ffi_cmd; deploy_cmd; hot_reload_cmd; shell_cmd; rpc_cmd; observe_cmd; diagnose_cmd; top_cmd; status_cmd; topology_cmd; cluster_cmd; host_cmd; completions_cmd; help_cmd ]
  in
  let main =
    Cmd.group ~default:default_term
      (Cmd.info "forge" ~version:Version.version
         ~doc:"The March package manager and build tool"
         ~man:(offline_man_blocks @ archive_man_blocks ()))
      cmds
  in
  (* A malformed TOML file (a dependency's forge.toml, an archive manifest,
     lint config) is a user error, not an internal one: report it like the
     other command errors. Project.load reports its own forge.toml errors with
     the file name; this catches the other readers. Everything else keeps
     cmdliner's internal-error report and exit code. *)
  let code =
    try Cmd.eval ~catch:false ~argv main with
    | Toml.Parse_error m -> Printf.eprintf "error: TOML parse error, %s\n%!" m; 1
    | Cmd_build.Grant_error m | Cmd_build.Ffi_dependency_error m | Cmd_audit.Baseline_error m ->
      Printf.eprintf "error: %s\n%!" m; 1
    | e ->
      Printf.eprintf "forge: internal error, uncaught exception:\n%s\n%!"
        (Printexc.to_string e);
      125
  in
  exit code
