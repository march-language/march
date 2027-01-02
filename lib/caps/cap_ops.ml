(* See cap_ops.mli. *)

type cls =
  | Checked of { entry : string list; gated : bool }
  | Use
  | Internal

let c ?(gated = true) entry = Checked { entry; gated }

let table : (string * cls) list = [
  ("gpu_dispatch_check_raw", c ["Gpu.check_dispatch"]);
  ("gpu_readback_check_raw", c ["Gpu.check_readback"]);
  (* IO.Console *)
  ("print",                  c ["IO.write"]);
  ("println",                c ["IO.puts"; "println"]);
  ("print_line",             c ["IO.puts"; "println"]);
  ("print_stderr",           c ["IO.warn"; "IO.write_err"]);
  ("io_read_line",           c ["IO.read_line"; "IO.gets"]);
  ("io_read_line_opt",       c ["IO.read_line_opt"]);
  ("io_read_byte",           c ["IO.read_byte"]);
  (* IO.FileRead / IO.FileWrite / IO.FileSystem: path conveniences *)
  ("file_exists",            c ["File.exists"]);
  ("file_read",              c ["File.read"]);
  ("file_stat",              c ["File.stat"]);
  ("dir_exists",             c ["Dir.exists"]);
  ("dir_list",               c ["Dir.list"]);
  ("file_write",             c ["File.write"]);
  ("file_append",            c ["File.append"]);
  ("file_append_sync",       c ["File.append_sync"]);
  ("file_delete",            c ["File.delete"]);
  ("file_symlink",           c ["File.symlink"]);
  ("file_read_link",         c ["File.read_link"]);
  ("file_real_path",         c ["File.real_path"]);
  ("file_rename",            c ["File.rename"]);
  ("file_copy",              c ["File.copy"]);
  ("dir_mkdir",              c ["Dir.mkdir"]);
  ("dir_mkdir_p",            c ["Dir.mkdir_p"]);
  ("dir_rmdir",              c ["Dir.rmdir"]);
  ("dir_rm_rf",              c ["Dir.rm_rf"]);
  (* opens that phase 2 turns into handles, and gates *)
  ("file_open",              c ~gated:false ["File.open"; "File.with_open"; "File.with_lines"; "File.each_line"]);
  ("file_open_write",        c ~gated:false ["File.open_write"; "File.with_open_write"]);
  ("dir_open",               c ~gated:false ["File.open_dir"]);
  ("dir_open_write",         c ~gated:false ["File.open_dir_write"]);
  ("csv_open",               c ~gated:false ["Csv.each_row"; "Csv.read_all"]);
  (* IO.NetConnect and descendants *)
  ("tcp_connect",            c ~gated:false ["Socket.connect"]);
  ("tcp_connect_timeout",    c ~gated:false ["Socket.connect_timeout"]);
  ("unix_connect",           c ~gated:false ["Socket.connect_unix"]);
  ("dist_monitor_register",  Internal);
  ("dist_monitor_pending",   Internal);
  ("dist_monitor_ack",       Internal);
  ("dist_monitor_forget_node", Internal);
  ("dns_resolve",            c ["Dns.resolve"]);
  ("udp_open",               c ~gated:false ["Udp.open_with"]);
  ("udp_resolve",            c ~gated:false ["Udp.resolve"]);
  ("tls_client_ctx",         c ~gated:false ["Tls.client_ctx"]);
  ("tls_server_ctx",         c ~gated:false ["Tls.server_ctx"]);
  ("quic_connect",           c ~gated:false ["Quic.connect"]);
  (* IO.NetListen *)
  ("tcp_listen",             c ~gated:false ["HttpServer.listen"]);
  ("quic_listen",            c ~gated:false ["Quic.listen"]);
  ("http_server_listen",     c ~gated:false ["HttpServer.listen"]);
  ("http_server_spawn_n",    c ~gated:false ["HttpServer.spawn_n"]);
  ("http_server_plain_listener", c ~gated:false ["HttpServer.plain_listener"]);
  ("http_server_add_listener", c ~gated:false ["HttpServer.plain_listener"; "HttpServer.listener"]);
  ("http_server_bind_host",  c ~gated:false ["HttpServer.bind_host"]);
  ("http_server_wait",       Use);
  ("http_server_set_timeouts", Use);
  ("http_server_set_max_request", Use);
  ("http_server_set_main_protocols", Use);
  ("http_server_set_http3", Use);
  ("http_server_tls_configure", Use);
  ("http_server_reload_tls", Use);
  (* IO.Process *)
  ("process_env",            c ["Process.env"; "System.env"]);
  ("process_set_env",        c ["Process.set_env"; "System.put_env"]);
  ("process_cwd",            c ["Process.cwd"; "System.cwd"]);
  ("process_argv",           c ["Process.argv"; "System.argv"]);
  ("process_pid",            c ["Process.pid"; "System.pid"]);
  ("process_exit",           c ["Process.exit"; "System.exit"]);
  ("process_spawn_sync",     c ["Process.run"; "System.cmd"]);
  ("process_spawn_inherit",  c ["Process.run_inherit"]);
  ("process_spawn_lines",    c ["Process.run_stream"]);
  ("process_spawn_async",    c ~gated:false ["Process.spawn_async"]);
  (* IO.Clock *)
  ("unix_time",              c ["System.now"]);
  ("unix_time_ms",           c ["System.now_ms"]);
  ("uuid_v7",                c ["UUID.v7"]);
  (* IO.Random *)
  ("random_bytes",           c ["Crypto.random_bytes"]);
  ("stdlib_random_bytes",    c ["Crypto.random_bytes"]);
  ("uuid_v4",                c ["UUID.v4"]);
  ("random_int",             c ["Random.int"]);
  (* IO.Signal *)
  ("signal_watch",           c ["Signal.watch"]);
  ("signal_unwatch",         Use);
  ("signal_raise_self",      c ["Signal.raise"]);
  (* IO.Spawn *)
  ("task_spawn",             c ["Task.async"]);
  (* No entry point: only the interpreter links a task to an actor
     ([no_entry_point] says so in the gate's hint). *)
  ("task_spawn_link",        c []);
  ("task_spawn_steal",       c ["Task.async_steal"]);
  ("task_spawn_with_cancel", c ["Task.async_cancellable"]);
  ("get_work_pool",          Use);
  (* IO.Mut: opening a table by name is checked; using it is not *)
  ("vault_acquire_typed",    c ["Vault.new"; "Vault.open"; "Vault.whereis";
                               "Vault.ns_set"; "Vault.ns_get"]);
  ("vault_new",              c ["Vault.new"]);
  ("vault_whereis",          c ["Vault.whereis"]);
  ("vault_ns_set",           c ["Vault.ns_set"]);
  ("vault_ns_get",           c ["Vault.ns_get"]);
  ("vault_ns_drop",          c ["Vault.ns_drop"]);
  ("vault_set",              Use);
  ("vault_set_ttl",          Use);
  ("vault_drop",             Use);
  ("vault_update",           Use);
  ("vault_put_new",          Use);
  ("vault_incr",             Use);
  ("vault_push_capped",      Use);
  ("vault_reap",             Use);
  ("vault_close",            Use);
  (* IO.Registry (ocap p2b): finding an actor by name and registering one are
     opens.  Charged at compile time and judged against name scopes, and
     checked at run time by the four `Actor` wrappers
     (`Authority.check("IO.Registry", name)`, target "" for the listing),
     which return `Result(_, CapError)`.  All four builtins are stdlib-only. *)
  ("actor_register",         c ["Actor.register"]);
  ("actor_unregister",       c ["Actor.unregister"]);
  ("actor_whereis",          c ["Actor.whereis"]);
  ("actor_registered",       c ["Actor.registered"]);
]

let classify name = List.assoc_opt name table

let gated =
  List.filter_map (function
      | (n, Checked { entry; gated = true }) -> Some (n, entry)
      | _ -> None)
    table

let shadowed_by_stdlib = [ "println" ]

let rename_differs = [
  ("gpu_dispatch_check_raw", "the checked entry returns Result(Unit, CapError)");
  ("gpu_readback_check_raw", "the checked entry returns Result(Unit, CapError)");
  ("print_stderr", "`IO.warn` adds a newline");
  ("task_spawn", "`Task.async` takes a zero-argument function");
  ("task_spawn_steal", "`Task.async_steal` takes a zero-argument function");
  ("task_spawn_with_cancel", "`Task.async_cancellable` takes a zero-argument function");
]

let no_entry_point = [
  ("task_spawn_link",
   "there is no replacement: only the interpreter links a task to an actor, \
    and the compiled and JavaScript task runtimes have no link; use \
    `Task.async` and watch the actor with `monitor` or `is_alive`");
]

let stdlib_only_hint name =
  let hint =
    match List.assoc_opt name gated with
    | None -> None
    | Some [] -> List.assoc_opt name no_entry_point
    | Some [ e ] -> Some (Printf.sprintf "use `%s`" e)
    | Some (e :: rest) ->
      Some (Printf.sprintf "use `%s` (or %s)" e
              (String.concat ", " (List.map (Printf.sprintf "`%s`") rest))) in
  (* A row with no machine fix says why in the hint, so "use `IO.warn`"
     does not read as a drop-in. *)
  match hint, List.assoc_opt name rename_differs with
  | Some h, Some why -> Some (Printf.sprintf "%s (%s)" h why)
  | h, _ -> h
