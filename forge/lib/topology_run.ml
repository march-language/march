(** Running a topology app locally (distributed-deploys plan, build step 3:
    II.3 "forge run"; D9).

    - [run_level0]: [forge run] on a project with a topology.toml. Always
      compiled (the cluster runner is compiled-only; an interpreted run is
      not available to a topology app, and forge says so), with
      [--topology .forge/topology.json], so the compiler generates [main].
      The one process runs every pool (D9).
    - [run_processes]: [forge run --processes]. One build per distinct
      build (the shared one for every non-isolated pool, and one per isolated
      pool, each restricted with [--topology-pools]), then one process per
      pool replica through [Procs]: [MARCH_POOLS=<pool>],
      [MARCH_NODE_NAME=<pool>-<n>], a [Procs.free_port] cluster port, seeds
      pointing at every other process, [MARCH_NODE_LABELS] from the overlay's
      hosts. forge's own SIGINT/SIGTERM stops them all (each drains), and
      [--fail-fast] stops them all when one exits.
    - [compiler_derived]: each pool's derived caps and initiated roles, as
      the compiler computes them ([march --topology ... --emit-core-ast]'s
      [topology] object), for [forge topology export]. *)

let ( let* ) = Result.bind

(** Run [cmd] through the shell and return its stdout; stderr passes through. *)
let capture_stdout cmd : int * string =
  let ic = Unix.open_process_in cmd in
  let buf = Buffer.create 65536 in
  (try
     while true do
       Buffer.add_channel buf ic 1
     done
   with End_of_file -> ());
  let rc = match Unix.close_process_in ic with
    | Unix.WEXITED n -> n
    | Unix.WSIGNALED _ | Unix.WSTOPPED _ -> 255
  in
  (rc, Buffer.contents buf)

(** The pools' derived caps and initiated roles from the compiler. Requires
    the digest to have been written ([Topology.gate] or [topology check]). *)
let compiler_derived (proj : Project.project)
  : ((string * (string list * string list)) list, string) result =
  let root = proj.Project.root in
  let* entry = Project.entry proj in
  let digest = Topology.digest_file ~root in
  let* prefix = match Cmd_build.lib_path_env proj with
    | p -> Ok p | exception Cmd_build.Grant_error m -> Error m in
  let cmd =
    Printf.sprintf "%smarch --topology %s --emit-core-ast %s"
      prefix (Filename.quote digest) (Filename.quote entry)
  in
  let (rc, out) = capture_stdout cmd in
  match (try Ok (Yojson.Safe.from_string out) with Yojson.Json_error m -> Error m) with
  | Error m ->
    Error (Printf.sprintf "the compiler did not produce its analysis (exit %d): %s" rc m)
  | Ok json ->
    let module U = Yojson.Safe.Util in
    (match U.member "topology" json with
     | `Assoc _ as topo ->
       (match U.member "pools" topo with
        | `Assoc pools ->
          let strs j = List.map U.to_string (U.to_list j) in
          Ok (List.map (fun (name, p) ->
              (name, (strs (U.member "caps" p), strs (U.member "initiates" p)))) pools)
        | _ -> Error "the compiler's topology object has no pools")
     | _ ->
       if rc <> 0 then Error "the program does not typecheck, so its capabilities cannot be derived"
       else Error "this compiler does not report a topology object (it predates build step 3)")

(** Every `place.on` label the topology names: a level-0 process carries them
    all, so every role is offered somewhere when every pool shares one node. *)
let all_place_labels (t : Topology.t) =
  List.sort_uniq String.compare
    (List.filter_map (fun (r : Topology.role) -> Option.bind r.place (fun p -> p.Topology.on)) t.roles)

let interpreted_notice =
  "forge run: this is a topology app (topology.toml), so it runs compiled: \
   the cluster runner that serves its roles is compiled-only\n"

(** Start [argv] in the foreground with [env] added, forge ignoring SIGINT
    while it runs so a Ctrl-C reaches the program (which drains) and forge
    reports how it ended. *)
let run_foreground ~env argv : (unit, string) result =
  let environment =
    Array.append
      (Array.of_list (List.map (fun (k, v) -> k ^ "=" ^ v) env))
      (Array.of_list
         (List.filter (fun kv ->
              not (List.exists (fun (k, _) ->
                  let p = k ^ "=" in
                  String.length kv >= String.length p && String.sub kv 0 (String.length p) = p) env))
             (Array.to_list (Unix.environment ()))))
  in
  let old_int = Sys.signal Sys.sigint Sys.Signal_ignore in
  let old_term = Sys.signal Sys.sigterm Sys.Signal_ignore in
  Fun.protect
    ~finally:(fun () -> Sys.set_signal Sys.sigint old_int; Sys.set_signal Sys.sigterm old_term)
    (fun () ->
       match Unix.create_process_env argv.(0) argv environment Unix.stdin Unix.stdout Unix.stderr with
       | exception Unix.Unix_error (e, _, _) -> Error (Unix.error_message e)
       | pid ->
         let rec wait () =
           match Unix.waitpid [] pid with
           | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
           | (_, st) -> st
         in
         (match wait () with
          | Unix.WEXITED 0 -> Ok ()
          | st -> Error (Printf.sprintf "program %s" (Procs.string_of_status st))))

(** One process to start: its name, pool, labels and which build it runs. *)
type slot = { s_name : string; s_pool : string; s_labels : string list; s_build : string }

(** The distinct builds: ("shared", non-isolated pools) and (pool, [pool])
    per isolated pool. *)
let builds_of (t : Topology.t) : (string * string list) list =
  let shared = List.filter (fun (p : Topology.pool) -> not p.isolate) t.pools in
  (if shared = [] then [] else [ ("shared", List.map (fun (p : Topology.pool) -> p.pool_name) shared) ])
  @ List.filter_map (fun (p : Topology.pool) -> if p.isolate then Some (p.pool_name, [ p.pool_name ]) else None) t.pools

(** One slot per host of each pool in the overlay, or one when it lists none. *)
let slots_of (t : Topology.t) : slot list =
  List.concat_map (fun (p : Topology.pool) ->
      let build = if p.isolate then p.pool_name else "shared" in
      let hosts = if p.hosts = [] then [ { Topology.host = ""; labels = [] } ] else p.hosts in
      List.mapi (fun i (h : Topology.host) ->
          { s_name = Printf.sprintf "%s-%d" p.pool_name (i + 1); s_pool = p.pool_name;
            s_labels = h.labels; s_build = build })
        hosts)
    t.pools

(** The environment of each slot: its pool, name, port and the others as seeds. *)
let slot_envs ~secret (slots : slot list) (ports : int list) : (slot * (string * string) list) list =
  let addrs = List.map (fun p -> "127.0.0.1:" ^ string_of_int p) ports in
  List.map2 (fun (s, port) addr ->
      let seeds = List.filter (fun a -> a <> addr) addrs in
      (s, [ ("MARCH_POOLS", s.s_pool);
            ("MARCH_NODE_NAME", s.s_name);
            ("MARCH_NODE_PORT", string_of_int port);
            ("MARCH_NODE_ADVERTISE", addr);
            ("MARCH_CLUSTER_NODES", String.concat "," seeds);
            ("MARCH_NODE_LABELS", String.concat "," s.s_labels);
            ("MARCH_CLUSTER_SECRET", secret) ]))
    (List.combine slots ports) addrs

(** The module a hot-reload build reloads: the entry file's top module
    ([--hot-reload <Prefix>] makes every module under it a boundary). *)
let entry_module (proj : Project.project) : (string, string) result =
  let* entry = Project.entry proj in
  match Topology.parse_module entry with
  | Ok m -> Ok m.March_ast.Ast.mod_name.txt
  | Error e -> Error (Printf.sprintf "%s does not parse: %s" entry e)

(** Compiler flags for a hot-reload base build of [proj]: the boundary
    prefix and, when one is known, the public key activations must be
    signed with. *)
let hot_reload_flags ?pubkey (proj : Project.project) : (string, string) result =
  (* A configured [hot-reload] module_prefix wins over the entry module: it
     is what `forge build` and `forge deploy hot` use. *)
  let* prefix =
    match proj.Project.hot_reload with
    | Some { Project.hr_module_prefix = Some p; _ } -> Ok p
    | _ -> entry_module proj
  in
  let pubkey = match pubkey with
    | Some k -> k
    | None -> (match proj.Project.hot_reload with
        | Some { Project.hr_public_key = Some k; _ } -> k
        | _ -> "")
  in
  Ok (" --hot-reload " ^ Filename.quote prefix
      ^ (if pubkey = "" then "" else " --signing-pubkey " ^ Filename.quote pubkey))

(** What a run starts, and how it stops it: worked out before anything starts,
    by the March program when there is one ([planned]). *)
type plan = {
  outputs : (string * string) list;  (** each build's name, and where its program is *)
  slots : slot list;                 (** the processes; none when one runs every pool *)
  labels : string list;              (** [all_place_labels] *)
  control : bool;                    (** the topology has a [[control]] section *)
  hard_ms : int;                     (** how long a node may take to drain *)
}

let default_hard_ms = 120000

(** The plan, in OCaml: load the topology and build what is needed. *)
let plan_here ?env ~processes ~dump_phases ~extra_flags ~(proj : Project.project) () : (plan, string) result =
  if proj.Project.project_type = Project.Lib then Error "this is a library: there is no program to compile and run" else
  let* t = match Topology.load ~root:proj.Project.root ?env () with
    | Ok t -> Ok t
    | Error ds ->
      List.iter (fun d -> prerr_endline (Topology.render_diag d)) ds;
      Error "topology check failed"
  in
  let* extra_flags = extra_flags in
  let build ?pools ?output_suffix () =
    Cmd_build.build ~release:false ~dump_phases ?topology_pools:pools ?output_suffix ?topology_env:env ~extra_flags () in
  let* outputs =
    if not processes then Result.map (fun out -> [ ("all", out) ]) (build ())
    else
      List.fold_left (fun acc (name, pools) ->
          let* acc = acc in
          let* out = build ~pools ~output_suffix:("-" ^ name) () in
          Ok (acc @ [ (name, out) ]))
        (Ok []) (builds_of t)
  in
  Ok { outputs; slots = (if processes then slots_of t else []); labels = all_place_labels t;
       control = t.Topology.control <> None;
       hard_ms = (match t.drain with Some { hard_ms = Some n; _ } -> n | _ -> default_hard_ms) }

(** What the March program wrote (forge/march/topology_run.march). *)
let plan_of_json text : (plan, string) result =
  let module U = Yojson.Safe.Util in
  let strs j = List.map U.to_string (U.to_list j) in
  match
    let j = Yojson.Safe.from_string text in
    { outputs = List.map (fun (k, v) -> (k, U.to_string v)) (U.to_assoc (U.member "outputs" j));
      slots = List.map (fun s ->
          { s_name = U.to_string (U.member "name" s); s_pool = U.to_string (U.member "pool" s);
            s_labels = strs (U.member "labels" s); s_build = U.to_string (U.member "build" s) })
          (U.to_list (U.member "slots" j));
      labels = strs (U.member "labels" j);
      control = U.to_bool (U.member "control" j);
      hard_ms = Option.value ~default:default_hard_ms (U.to_int_option (U.member "hard_ms" j)) }
  with
  | p -> Ok p
  | exception (Yojson.Json_error m | U.Type_error (m, _)) -> Error ("cannot read the plan of the run: " ^ m)

(** The March program does it when there is one and the toolchain can say what
    the sources declare. [extra_flags] is worked out here (it takes the
    parser); when that failed, [plan_here] says so in its place. *)
let planned ?env ~processes ~dump_phases ~extra_flags ~(proj : Project.project) () : (plan, string) result =
  match extra_flags with
  | Ok flags when Topology.program_checks ~root:proj.Project.root ->
    let file = Filename.temp_file "forge_plan" ".json" in
    Fun.protect ~finally:(fun () -> try Sys.remove file with Sys_error _ -> ()) (fun () ->
        match
          March_program.run_result ~deps:(March_program.Unchecked { quiet = false })
            ([ "topology-plan" ] @ (if processes then [ "--processes" ] else [])
             @ (match env with Some e -> [ "--env"; e ] | None -> [])
             @ (if dump_phases then [ "--dump-phases" ] else [])
             @ (if flags = "" then [] else [ "--after-flags"; flags ])
             @ [ "--plan-file"; file ])
        with
        | Some (Error _ as e) -> e
        | Some (Ok ()) -> plan_of_json (In_channel.with_open_bin file In_channel.input_all)
        | None -> plan_here ?env ~processes ~dump_phases ~extra_flags ~proj ())
  | _ -> plan_here ?env ~processes ~dump_phases ~extra_flags ~proj ()

(** [forge run] on a topology app: one process, every pool. *)
let run_level0 ?env ~(proj : Project.project) ~compiled ~dump_phases ~args () : (unit, string) result =
  if not compiled then prerr_string interpreted_notice;
  let* plan = planned ?env ~processes:false ~dump_phases ~extra_flags:(Ok "") ~proj () in
  let defaults =
    List.filter (fun (k, _) -> Sys.getenv_opt k = None)
      [ ("MARCH_NODE_NAME", "local-1");
        ("MARCH_NODE_PORT", string_of_int (Procs.free_port ()));
        ("MARCH_NODE_LABELS", String.concat "," plan.labels) ]
  in
  run_foreground ~env:defaults (Array.of_list (List.assoc "all" plan.outputs :: args))

(** The control plane's settings for one process of a local cluster, when the
    topology has a [[control]] section: its own directory for the releases
    and the audit log, and its control API on its cluster port plus
    [control_port_offset] (every process shares this machine, so the
    topology's one control port cannot serve them all). *)
let control_port_offset = 1000

let control_dir ~root name = Filename.concat (Reconcile.run_dir ~root) (name ^ ".control")

let control_env ~root (plan : plan) name =
  if not plan.control then []
  else
    [ ("MARCH_CONTROL_DIR", control_dir ~root name);
      ("MARCH_CONTROL_PORT_OFFSET", string_of_int control_port_offset) ]

(** What [start_processes] started: the procs, in start order, and the
    recorded run. *)
type started = { procs : Procs.proc list; state : Reconcile.state; plan : plan }

(** Build and start one process per pool replica, record them in
    [.forge/run/state.json], and return without waiting. Each process gets
    [MARCH_TOPOLOGY_FILE] (the digest, which it re-reads on SIGHUP) and
    [MARCH_TOPOLOGY_STATUS] (where it reports its offers); with
    [hot_reload], a reload socket ([MARCH_HOT_RELOAD_SOCKET]). [extra_env]
    is added to every process. *)
let start_processes ?env ?(hot_reload = false) ?pubkey ?(extra_env = []) ?log
    ~(proj : Project.project) ~compiled ~dump_phases ~args () : (started, string) result =
  if not compiled then prerr_string interpreted_notice;
  let root = proj.Project.root in
  let extra_flags = if hot_reload then hot_reload_flags ?pubkey proj else Ok "" in
  let* plan = planned ?env ~processes:true ~dump_phases ~extra_flags ~proj () in
  let slots = plan.slots in
  (* With a control plane each process also listens [control_port_offset]
     above its port: no other process may be given that one. *)
  let ports = Procs.free_ports ?also:(if plan.control then Some control_port_offset else None) (List.length slots) in
  let secret = Sys.getenv_opt "MARCH_CLUSTER_SECRET" |> Option.value ~default:("forge-run-" ^ proj.Project.name) in
  let log = match log with
    | Some l -> l
    | None -> { (Procs.default_log_sink ~root) with Procs.follow = Some (fun line -> print_string line; flush stdout) }
  in
  let digest = Topology.digest_file ~root in
  Reconcile.mkdir_p (Reconcile.run_dir ~root);
  (* What the nodes are given: the reconciler's observed state. *)
  Reconcile.record_applied ~root;
  let started =
    List.map (fun (s, env) ->
        let binary = List.assoc s.s_build plan.outputs in
        let status_path = Reconcile.status_file ~root s.s_name in
        (try Sys.remove status_path with Sys_error _ -> ());
        let socket = if hot_reload then Some (Reconcile.socket_path ~root s.s_name) else None in
        Option.iter (fun p -> try Sys.remove p with Sys_error _ -> ()) socket;
        let env =
          env
          @ [ ("MARCH_TOPOLOGY_FILE", digest); ("MARCH_TOPOLOGY_STATUS", status_path) ]
          @ (match socket with Some p -> [ ("MARCH_HOT_RELOAD_SOCKET", p) ] | None -> [])
          @ control_env ~root plan s.s_name
          @ extra_env
        in
        let port = int_of_string (List.assoc "MARCH_NODE_PORT" env) in
        Printf.printf "forge run: starting %s (pool %s, port %d)\n%!" s.s_name s.s_pool port;
        let p = Procs.spawn ~name:s.s_name ~env ~argv:(Array.of_list (binary :: args)) ~log in
        (p, { Reconcile.name = s.s_name; pool = s.s_pool; pid = Procs.pid p; port; socket;
              labels = s.s_labels; status_path; log = Procs.log_path p; host = "" }))
      (slot_envs ~secret slots ports)
  in
  let state = { Reconcile.forge_pid = Unix.getpid (); env; started_at = Unix.gettimeofday ();
                nodes = List.map snd started } in
  Reconcile.write_state ~root state;
  Ok { procs = List.map fst started; state; plan }

(** [forge run --processes]: one process per pool replica, supervised until
    they all exit; the run is recorded for [forge topology apply|status]
    while it lasts. *)
let run_processes ?env ?(hot_reload = false) ~(proj : Project.project) ~compiled ~dump_phases ~fail_fast ~args ()
  : (unit, string) result =
  let root = proj.Project.root in
  let* st = start_processes ?env ~hot_reload ~proj ~compiled ~dump_phases ~args () in
  let results =
    Fun.protect ~finally:(fun () -> Reconcile.remove_state ~root)
      (fun () -> Procs.supervise ~fail_fast ~grace_ms:(st.plan.hard_ms + 2000) st.procs)
  in
  let bad =
    List.filter (fun (_, st) -> match st with Unix.WEXITED 0 -> false | _ -> true) results
  in
  List.iter (fun (n, st) -> Printf.printf "forge run: %s %s\n%!" n (Procs.string_of_status st)) results;
  if bad = [] then Ok ()
  else Error (Printf.sprintf "%d of %d processes did not exit cleanly (logs in %s)"
                (List.length bad) (List.length results) (Filename.concat root ".forge/run"))
