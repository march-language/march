(** [forge observe]: one request to a node's observe socket, its reply
    envelope printed as JSON (R1.4 of
    specs/plans/2026-09-28-observe-recon-shell-plan.md; the TUI is R7).

    Targets, in order: [--socket PATH] (a local observe socket, as set by
    MARCH_OBSERVE_SOCKET), else the forge.toml [hot-reload] hosts ([--env]
    picks the [[hot-reload.env]] entries of that name, as for
    [forge hot-reload status]), reached over ssh at ["<reload socket>.observe"].

    The request is the positional words ([ACTORS mbox 20], [ACTOR 42], ...),
    or [SNAPSHOT] with the [--section]s given, or [SNAPSHOT] alone. *)

(** The request line: explicit words win; otherwise SNAPSHOT, narrowed by
    any sections. *)
let request_of ~(words : string list) ~(sections : string list) : (string, string) result =
  match words, sections with
  | [], [] -> Ok "SNAPSHOT"
  | [], ss -> Ok ("SNAPSHOT " ^ String.concat "," ss)
  | w :: _ as ws, [] -> Ok (String.concat " " (String.uppercase_ascii w :: List.tl ws))
  | _ :: _, _ :: _ -> Error "observe: give a request or --section, not both"

(** The hosts [forge observe] queries for this project, optionally only the
    [[hot-reload.env]] entries named [env]. *)
let hosts_of (hr : Project.hot_reload_config) ~(env : string) : (Hosts.host list, string) result =
  let all =
    if hr.Project.hr_envs <> [] then List.map Hosts.of_hot_reload_env hr.Project.hr_envs
    else Option.to_list (Hosts.of_flat_config hr)
  in
  let picked = if env = "" then all else List.filter (fun h -> h.Hosts.name = env) all in
  match picked with
  | [] when env <> "" -> Error (Printf.sprintf "observe: no [[hot-reload.env]] named %s" env)
  | [] -> Error "observe: no host to observe: give --socket, or set [hot-reload] ssh_host in forge.toml"
  | hs -> Ok hs

let print_reply ~json (reply : Yojson.Safe.t) =
  print_endline (if json then Yojson.Safe.to_string reply else Yojson.Safe.pretty_to_string reply)

(** A debug request ([--state], [--crashes-full]): signed with the deploy
    key, so it is built here rather than taken from the positional words. *)
type trace_limit = Max_events of int | Rate of int * int

type debug =
  | No_debug
  | State of { pid : int; timeout_ms : int }
  | Crashes_full of int option
  | Trace_start of { fns : string; limit : trace_limit; ring : int option;
                     events : string list; pids : int list }
  | Trace_drain of { session : int; max : int option }
  | Trace_stop of int

(** The actor-event kinds a trace session can record, and how many pids it may
    name (the node enforces both; this is the early, readable refusal). *)
let trace_event_kinds = [ "sent"; "received"; "spawned"; "exited"; "dropped" ]
let max_trace_pids = 8

(** The longest [--state --timeout-ms] forge allows: the client reads the
    reply with a 10 s socket timeout ([Remote.connect_with_timeout]), so a
    node waiting its own maximum of 10 s would answer just after forge gave
    up, and the user would see a socket error instead of ["timeout"]. *)
let max_state_timeout_ms = 8000

(** A debug request, ready to sign: the verb, its fields, and the key. The
    node's boot id (HELLO) is added per target, just before signing. *)
let debug_request (d : debug) : ((boot:string -> string) option, string) result =
  match d with
  | No_debug -> Ok None
  | State { timeout_ms; _ } when timeout_ms < 0 || timeout_ms > max_state_timeout_ms ->
    Error (Printf.sprintf
             "observe: --timeout-ms must be between 0 and %d (forge waits at most 10 s for a reply)"
             max_state_timeout_ms)
  | Trace_start { events; pids; fns; _ } when events <> [] && pids = [] ->
    ignore fns;
    Error "observe: --events needs --pids: actor events are recorded only for the actors you name (1 to 8)"
  | Trace_start { events; pids; _ } when events = [] && pids <> [] ->
    Error "observe: --pids needs --events"
  | Trace_start { pids; _ } when List.length pids > max_trace_pids || List.exists (fun p -> p < 0) pids ->
    Error (Printf.sprintf "observe: --pids takes 1 to %d non-negative pids" max_trace_pids)
  | Trace_start { events; _ } when List.exists (fun k -> not (List.mem k trace_event_kinds)) events
                                   || List.length (List.sort_uniq compare events) <> List.length events ->
    Error (Printf.sprintf "observe: --events takes each of %s at most once"
             (String.concat ", " trace_event_kinds))
  | Trace_start { fns; events; _ } when events = [] && (fns = "" || fns = "-") ->
    Error "observe: --trace-start needs boundary function names, or - with --events and --pids"
  | Trace_start { limit = Max_events n; _ } when n < 1 || n > 65536 ->
    Error "observe: --max-events must be between 1 and 65536"
  | Trace_start { limit = Rate (n, s); _ } when n < 1 || n > 100000 || s < 1 || s > 3600 ->
    Error "observe: --rate N/SECS needs N in 1..100000 and SECS in 1..3600"
  | _ ->
    match Cmd_hot_reload.read_sk_raw () with
    | Error m -> Error ("observe: " ^ m)
    | Ok sk ->
      let verb, fields = match d with
        | State { pid; timeout_ms } ->
          "STATE", [ Printf.sprintf "pid:%d" pid; Printf.sprintf "timeout_ms:%d" timeout_ms ]
        | Crashes_full n ->
          "CRASHES_FULL", (match n with Some n -> [ Printf.sprintf "n:%d" n ] | None -> [])
        | Trace_start { fns; limit; ring; events; pids } ->
          "TRACE_START",
          (match limit with
           | Max_events n -> [ Printf.sprintf "count:%d" n ]
           | Rate (n, s) -> [ Printf.sprintf "rate:%d" n; Printf.sprintf "per_s:%d" s ])
          @ (if fns = "" || fns = "-" then [] else [ "fn:" ^ fns ])
          @ (if events = [] then [] else [ "events:" ^ String.concat "," events ])
          @ (if pids = [] then []
             else [ "pids:" ^ String.concat "," (List.map string_of_int pids) ])
          @ (match ring with Some r -> [ Printf.sprintf "ring:%d" r ] | None -> [])
        | Trace_drain { session; max } ->
          "TRACE_DRAIN", Printf.sprintf "session:%d" session
                         :: (match max with Some m -> [ Printf.sprintf "max:%d" m ] | None -> [])
        | Trace_stop session -> "TRACE_STOP", [ Printf.sprintf "session:%d" session ]
        | No_debug -> assert false in
      Ok (Some (fun ~boot ->
          let now_ms = int_of_float (Unix.gettimeofday () *. 1000.) in
          let nonce = Observe_client.fresh_nonce () in
          Observe_client.signed_request ~sk ~nonce ~boot ~now_ms verb fields))

(** The boot id in a HELLO reply. *)
let boot_of (hello : Yojson.Safe.t) : (string, string) result =
  match Yojson.Safe.Util.(member "data" hello |> member "boot") with
  | `String b when b <> "" -> Ok b
  | _ -> Error "observe: the node's HELLO gave no boot id"
  | exception _ -> Error "observe: the node's HELLO gave no boot id"

(** The March program's status for a command that only asks
    (forge/march/cmd_observe.march); [None] when there is no program. *)
let in_march what ~socket ~env ~json rest : int option =
  March_program.run
    ((what :: (if json then [ "--json" ] else []))
     @ (match socket with Some p -> [ "--socket"; p ] | None -> [])
     @ (if env = "" then [] else [ "--env"; env ])
     @ rest)

(** {!in_march} for a command that fails with a message: it has printed it.
    Status 3: the program leaves the answer to [here]. *)
let march_or what ~socket ~env ~json rest (here : unit -> (unit, string) result) : (unit, string) result =
  match in_march what ~socket ~env ~json rest with
  | Some 0 -> Ok ()
  | Some 3 | None -> here ()
  | Some n -> exit n

(** Run one request; every target's reply is printed (one line each with
    [~json]).  The result is an error if any target failed. *)
let run_here ~debug ~(socket : string option) ~(env : string) ~(json : bool)
    ~(words : string list) ~(sections : string list) () : (unit, string) result =
  let request =
    match debug_request debug with
    | Error _ as e -> e
    | Ok (Some _) when words <> [] || sections <> [] ->
      Error "observe: give a debug flag alone, without a request or --section"
    | Ok (Some mk) -> Ok (`Signed mk)
    | Ok None -> Result.map (fun r -> `Plain r) (request_of ~words ~sections) in
  (* A signed request names the target's boot id, so it is built per target,
     after a HELLO. *)
  let send ask = function
    | `Plain r -> ask r
    | `Signed mk ->
      match ask "HELLO" with
      | Error _ as e -> e
      | Ok h -> match boot_of h with
        | Error _ as e -> e
        | Ok boot -> ask (mk ~boot) in
  let explain = if debug = No_debug then Fun.id else Observe_client.explain_debug_error in
  match request with
  | Error _ as e -> e
  | Ok request ->
    match socket with
    | Some path ->
      Result.map (print_reply ~json) (send (Observe_client.query_socket path) request)
      |> Result.map_error explain
    | None ->
      match Project.load () with
      | Error m -> Error m
      | Ok proj ->
        match proj.Project.hot_reload with
        | None -> Error "observe: no host to observe: give --socket, or add a [hot-reload] section to forge.toml"
        | Some hr ->
          match hosts_of hr ~env with
          | Error _ as e -> e
          | Ok hosts ->
            let failures = List.filter_map (fun h ->
                match send (Observe_client.query Remote.ssh h) request with
                | Ok reply -> print_reply ~json reply; None
                | Error m -> Some (h.Hosts.name ^ ": " ^ explain m)) hosts
            in
            if failures = [] then Ok () else Error (String.concat "; " failures)

(** A debug request as the March program takes it ([debug_of] in
    forge/march/forge.march): how many words, and the words. *)
let debug_words (d : debug) : string list =
  let n = string_of_int and opt = function Some x -> [ string_of_int x ] | None -> [] in
  let words = match d with
    | No_debug -> []
    | State { pid; timeout_ms } -> [ "state"; n pid; n timeout_ms ]
    | Crashes_full k -> "crashes" :: opt k
    | Trace_start { fns; limit; ring = _; events; pids } ->
      ("trace" :: (match limit with Max_events k -> [ "max"; n k ] | Rate (k, s) -> [ "rate"; n k; n s ]))
      @ [ fns; String.concat "," events; String.concat "," (List.map n pids) ]
    | Trace_drain { session; max } -> "drain" :: n session :: opt max
    | Trace_stop session -> [ "stop"; n session ] in
  if words = [] then [] else "--debug" :: n (List.length words) :: words

(** {!run_here}, in the March program.  The program reads the key itself. *)
let run ?(debug = No_debug) ~socket ~env ~json ~words ~sections () =
  let here () = run_here ~debug ~socket ~env ~json ~words ~sections () in
  match debug with
  | Trace_start { ring = Some _; _ } -> here ()   (* the command line has no flag for it *)
  | _ ->
    march_or "observe" ~socket ~env ~json
      (debug_words debug @ List.concat_map (fun s -> [ "--section"; s ]) sections @ ("--" :: words)) here

(* ── forge diagnose ──────────────────────────────────────────────────── *)

(** [forge diagnose]: two SNAPSHOTs [window_ms] apart from each target, the
    findings of [Diagnose] over them, the [march.diagnose/1] envelope printed
    per target. Returns the exit code: 0 nothing found, 1 warnings, 2 a
    critical finding, 3 a target could not be reached (the worst over all
    targets). [dump] writes the raw before/after pair (the fixture format of
    forge/test/fixtures/diagnose) for the first target. *)
let run_diagnose ~(socket : string option) ~(env : string) ~(json : bool)
    ~(window_ms : int) ~(dump : string option) () : int =
  match
    in_march "diagnose" ~socket ~env ~json
      ([ "--window"; string_of_int window_ms ] @ match dump with Some f -> [ "--dump"; f ] | None -> [])
  with
  | Some n -> n
  | None ->
  let targets : (string * (string -> (Yojson.Safe.t, string) result)) list =
    match socket with
    | Some path -> [ (path, Observe_client.query_socket path) ]
    | None ->
      match Project.load () with
      | Error m -> Printf.eprintf "error: %s\n%!" m; []
      | Ok proj ->
        match proj.Project.hot_reload with
        | None -> Printf.eprintf "error: no host: give --socket, or add a [hot-reload] section\n%!"; []
        | Some hr ->
          match hosts_of hr ~env with
          | Error m -> Printf.eprintf "error: %s\n%!" m; []
          | Ok hs -> List.map (fun h -> (h.Hosts.name, Observe_client.query Remote.ssh h)) hs
  in
  if targets = [] then 3
  else
    let dumped = ref false in
    List.fold_left (fun worst (name, ask) ->
        let code =
          match ask "SNAPSHOT" with
          | Error m -> Printf.eprintf "%s: %s\n%!" name m; 3
          | Ok before ->
            Unix.sleepf (float_of_int window_ms /. 1000.);
            match ask "SNAPSHOT" with
            | Error m -> Printf.eprintf "%s: %s\n%!" name m; 3
            | Ok after ->
              (match dump with
               | Some file when not !dumped ->
                 dumped := true;
                 Yojson.Safe.to_file file (`Assoc [ "before", before; "after", after ])
               | _ -> ());
              let fs = Diagnose.run ~before ~after in
              let node = match after with
                | `Assoc kv -> (match List.assoc_opt "node" kv with Some (`String n) -> n | _ -> name)
                | _ -> name in
              print_reply ~json (Diagnose.to_json ~node ~window_ms ~before ~after fs);
              Diagnose.exit_code fs
        in
        max worst code) 0 targets

(* ── forge top and forge status ──────────────────────────────────────── *)

let jm k = function `Assoc kv -> (match List.assoc_opt k kv with Some v -> v | None -> `Null) | _ -> `Null
let ji = function `Int n -> n | `Float f -> int_of_float f | _ -> 0
let jl = function `List xs -> xs | _ -> []
let js = function `String s -> s | _ -> ""

(** A node's one-line figures from a [SNAPSHOT mem,sched,crashes,actors]
    data object: what [forge status] prints and [forge top]'s header shows. *)
type summary = {
  actors : int;
  queued : int;
  rss_mb : int option;
  utilisation : float option;   (** lifetime, all schedulers *)
  crashes_hour : int;
  deepest : (int * string * int) option;  (** pid, name or type, waiting *)
}

let summary_of (data : Yojson.Safe.t) ~(now_ms : int) : summary =
  let mem = jm "mem" data and sched = jm "sched" data in
  let crashes = jl (jm "crashes" (jm "crashes" data)) in
  let rows = jl (jm "actors" (jm "actors" data)) in
  let waiting r = ji (jm "mbox" r) + ji (jm "held" r) in
  let label r = match jl (jm "names" r) with
    | `String n :: _ -> n
    | _ -> (match jm "type" r with `String t -> t | _ -> "?") in
  let deepest = List.fold_left (fun acc r ->
      match acc with
      | Some (_, _, w) when w >= waiting r -> acc
      | _ when waiting r = 0 -> acc
      | _ -> Some (ji (jm "pid" r), label r, waiting r)) None rows in
  { actors = ji (jm "actors" mem);
    queued = ji (jm "queued_messages" mem);
    rss_mb = (match jm "rss_bytes" mem with `Null -> None | v -> Some (ji v / 1_048_576));
    utilisation = (match jm "lifetime_utilisation" sched with
        | `Float f -> Some f | `Int n -> Some (float_of_int n) | _ -> None);
    crashes_hour = List.length (List.filter (fun e ->
        now_ms - ji (jm "at_ms" e) <= 3_600_000) crashes);
    deepest }

let summary_line (s : summary) : string =
  Printf.sprintf "actors %d, queued %d%s%s, crashes (1h) %d%s"
    s.actors s.queued
    (match s.rss_mb with Some m -> Printf.sprintf ", rss %d MB" m | None -> "")
    (match s.utilisation with Some u -> Printf.sprintf ", busy %.0f%%" (100. *. u) | None -> "")
    s.crashes_hour
    (match s.deepest with
     | Some (pid, name, w) -> Printf.sprintf ", deepest mailbox %s (pid %d) %d" name pid w
     | None -> "")

let summary_json (s : summary) : Yojson.Safe.t =
  `Assoc [
    "actors", `Int s.actors; "queued", `Int s.queued;
    "rss_mb", (match s.rss_mb with Some m -> `Int m | None -> `Null);
    "utilisation", (match s.utilisation with Some u -> `Float u | None -> `Null);
    "crashes_hour", `Int s.crashes_hour;
    "deepest", (match s.deepest with
        | Some (pid, name, w) -> `Assoc [ "pid", `Int pid; "name", `String name; "waiting", `Int w ]
        | None -> `Null);
  ]

let summary_request = "SNAPSHOT mem,sched,crashes,actors"

let reply_summary (reply : Yojson.Safe.t) : summary =
  summary_of (Observe_client.data_of reply) ~now_ms:(ji (jm "at_ms" reply))

let clip n s = if String.length s > n then String.sub s 0 n else s

(** One table row of a [TOP] reply: the actor, what it was ranked on, its
    size, and how it is supervised ([link]: supervised, spawned or none;
    [SUPERVISOR] its supervisor's pid and type, or the spawner; [POLICY]
    only for a supervisor). Fields an older node does not send read as 0 or
    empty. *)
let top_row_line (r : Yojson.Safe.t) : string =
  let name = match jl (jm "names" r) with `String n :: _ -> n | _ -> "" in
  let typ = match jm "type" r with `String t -> t | _ -> "" in
  let sup = match jm "parent" r with
    | `Int p ->
      string_of_int p ^ (match jm "parent_type" r with `String t when t <> "" -> " (" ^ t ^ ")" | _ -> "")
    | _ -> (match jm "spawned_by" r with `Int p -> "spawned by " ^ string_of_int p | _ -> "-") in
  let policy = match jm "supervisor" r with
    | `Assoc _ as sj ->
      Printf.sprintf "%s %d/%d in %ds, %d kids" (js (jm "strategy" sj)) (ji (jm "restarts_held" sj))
        (ji (jm "max_restarts" sj)) (ji (jm "window_secs" sj)) (ji (jm "children" r))
    | _ -> "-" in
  Printf.sprintf "%8d  %-20s %-18s %-9s %8d %9d %10d %7d  %-10s %-22s %s"
    (ji (jm "pid" r)) (clip 20 name) (clip 18 typ) (js (jm "status" r))
    (ji (jm "mbox" r)) (ji (jm "stack_bytes" r)) (ji (jm "value" r))
    (ji (jm "crashes" r) + ji (jm "child_crashes" r))
    (match jm "link" r with `String l -> l | _ -> "-") (clip 22 sup) policy

(** The column header [top_row_line]'s rows sit under; [sort] names the ranked column. *)
let top_header (sort : string) : string =
  Printf.sprintf "%8s  %-20s %-18s %-9s %8s %9s %10s %7s  %-10s %-22s %s" "PID" "NAME" "TYPE" "STATUS" "MBOX"
    "STACK" (String.uppercase_ascii sort) "CRASHES" "LINK" "SUPERVISOR" "POLICY (held/max in window)"

(** One [forge top] frame from a [TOP] reply and a summary. *)
let render_top ~(node : string) ~(sort : string) ~(window_ms : int option)
    (s : summary) (top : Yojson.Safe.t) : string =
  let b = Buffer.create 2048 in
  Printf.bprintf b "%s  %s\n" node (summary_line s);
  Printf.bprintf b "sorted by %s%s\n\n" sort
    (match window_ms with Some w -> Printf.sprintf " over %d ms" w | None -> "");
  Printf.bprintf b "%s\n" (top_header sort);
  List.iter (fun r -> Printf.bprintf b "%s\n" (top_row_line r))
    (jl (jm "top" (Observe_client.data_of top)));
  Buffer.contents b

let counter_sort s = List.mem s [ "slices"; "msgs_in"; "msgs_out" ]

(** [forge top]: one target, redrawn until interrupted ([once]: one frame,
    no screen control, for scripts). Counter sorts rank the change over the
    window, which is also the refresh; others refresh every
    max(1 s, 4 x the snapshot's cost). *)
let run_top ~(socket : string option) ~(env : string) ~(sort : string) ~(n : int)
    ~(window_ms : int) ~(once : bool) ?(json = false) () : (unit, string) result =
  march_or "top" ~socket ~env ~json
    ((if once then [ "--once" ] else [])
     @ [ "--sort"; sort; "--count"; string_of_int n; "--window"; string_of_int window_ms ]) @@ fun () ->
  let target =
    match socket with
    | Some path -> Ok (path, Observe_client.query_socket path)
    | None ->
      match Project.load () with
      | Error m -> Error m
      | Ok proj ->
        match proj.Project.hot_reload with
        | None -> Error "observe: no host to observe: give --socket, or add a [hot-reload] section to forge.toml"
        | Some hr ->
          match hosts_of hr ~env with
          | Error _ as e -> e
          | Ok (h :: _) -> Ok (h.Hosts.name, Observe_client.query Remote.ssh h)
          | Ok [] -> Error "observe: no host"
  in
  match target with
  | Error _ as e -> e
  | Ok (name, ask) ->
    let windowed = counter_sort sort in
    let top_req = Printf.sprintf "TOP %s %d%s" sort n
        (if windowed then " " ^ string_of_int window_ms else "") in
    let rec loop () =
      match ask top_req with
      | Error _ as e -> e
      | Ok top when json -> print_reply ~json:true top; Ok ()   (* the TOP envelope, one frame *)
      | Ok top ->
        match ask summary_request with
        | Error _ as e -> e
        | Ok snap ->
          let node = js (jm "node" snap) in
          let frame = render_top ~node:(if node = "" then name else node) ~sort
              ~window_ms:(if windowed then Some window_ms else None) (reply_summary snap) top in
          if once then (print_string frame; Ok ())
          else begin
            print_string ("\027[H\027[2J" ^ frame);
            flush stdout;
            if not windowed then begin
              let took = float_of_int (ji (jm "took_us" snap)) /. 1e6 in
              Unix.sleepf (Float.max 1.0 (4.0 *. took))
            end;
            loop ()
          end
    in
    loop ()

(** [forge status]: with a topology, its node report followed by each node's
    observe summary; otherwise the summary of each forge.toml [hot-reload]
    host (or of [--socket]). *)
let run_status ~(socket : string option) ~(env : string) ~(json : bool) () : (unit, string) result =
  march_or "status" ~socket ~env ~json [] @@ fun () ->
  let summarise name ask =
    match ask summary_request with
    | Ok reply -> (name, Ok (reply_summary reply))
    | Error m -> (name, Error m)
  in
  let print_all (topology_text : string option) results =
    if json then
      print_endline (Yojson.Safe.to_string (`Assoc [
          "proto", `String "march.status/1";
          "topology", (match topology_text with Some t -> `String t | None -> `Null);
          "nodes", `List (List.map (fun (name, r) ->
              `Assoc [ "name", `String name;
                       (match r with
                        | Ok s -> ("observe", summary_json s)
                        | Error m -> ("error", `String m)) ]) results) ]))
    else begin
      Option.iter print_string topology_text;
      List.iter (fun (name, r) ->
          match r with
          | Ok s -> Printf.printf "%s: %s\n" name (summary_line s)
          | Error m -> Printf.printf "%s: observe unavailable (%s)\n" name m) results
    end
  in
  match socket with
  | Some path -> print_all None [ summarise path (Observe_client.query_socket path) ]; Ok ()
  | None ->
    match Project.load () with
    | Error m -> Error m
    | Ok proj ->
      let root = proj.Project.root in
      if Sys.file_exists (Filename.concat root "topology.toml") then
        match Reconcile.status_nodes ?env:(if env = "" then None else Some env) ~root () with
        | Error m -> Error m
        | Ok (nodes, text) ->
          let results = List.filter_map (fun (st : Reconcile.node_status) ->
              let nd = st.Reconcile.node in
              match nd.Reconcile.socket with
              | None -> None
              | Some sock ->
                let h = { Hosts.name = nd.Reconcile.name; ssh = nd.Reconcile.host; socket = sock;
                          pubkey = ""; labels = nd.Reconcile.labels } in
                let transport = if nd.Reconcile.host = "" then Remote.local else Remote.ssh in
                Some (summarise nd.Reconcile.name (Observe_client.query transport h))) nodes in
          print_all (Some text) results; Ok ()
      else
        match proj.Project.hot_reload with
        | None -> Error "status: no topology.toml and no [hot-reload] section; give --socket"
        | Some hr ->
          match hosts_of hr ~env with
          | Error _ as e -> e
          | Ok hosts ->
            print_all None (List.map (fun h ->
                summarise h.Hosts.name (Observe_client.query Remote.ssh h)) hosts);
            Ok ()
