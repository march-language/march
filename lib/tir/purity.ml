(** Shared purity oracle.
    Conservative: returns [false] when uncertain.
    False negatives (treating pure as impure) are safe; false positives are not.

    Strategy: whitelist clearly-impure builtins. Any builtin name not on this
    list is assumed pure *for the purposes of fusion and inlining*, which only
    operate on stdlib list/math functions anyway.  User-defined function calls
    are conservatively treated as impure via the [ECallPtr] case. *)

(** Builtins that have observable side effects: IO, randomness, network,
    process control, actor/task creation, time. *)
let impure_builtins = [
  (* Console IO *)
  "print"; "println"; "print_line"; "march_print"; "march_println";
  "print_int"; "print_float"; "print_char";
  "read_line"; "io_read_line"; "io_read_line_opt"; "read_byte"; "io_read_byte"; "process_read_line";
  (* File IO *)
  "file_read_line"; "file_open"; "file_close";
  "file_open_write"; "file_write_handle"; "file_seek"; "file_flush";
  "dir_open"; "dir_open_write"; "file_open_at"; "dir_list_at";
  "file_read"; "file_write"; "file_write_line"; "file_append"; "file_append_sync";
  (* Network / TLS *)
  "tcp_connect"; "tcp_connect_timeout"; "tcp_send_all"; "tcp_recv_all"; "tcp_recv_exact"; "tcp_close"; "tcp_shutdown"; "tcp_local_port";
  "udp_open"; "udp_resolve"; "udp_connect"; "udp_close"; "udp_local_addr"; "udp_stats"; "udp_send_batch"; "udp_send_many"; "udp_recv_batch";
  "quic_listen"; "quic_connect"; "quic_accept"; "quic_local_port"; "quic_close_endpoint"; "quic_open"; "quic_accept_stream"; "quic_conn_info"; "quic_stats"; "quic_close"; "quic_write"; "quic_finish"; "quic_reset"; "quic_read"; "quic_stop";
  "sleep_ms";
  "tcp_recv_chunk_timeout"; "tcp_set_recv_timeout"; "tcp_recv_timeout";
  "tls_connect"; "tls_read"; "tls_read_timeout"; "tls_write"; "tls_close";
  (* Randomness / non-determinism *)
  "random_bytes"; "stdlib_random_bytes"; "random_int";
  "uuid_v4";
  (* Time *)
  "unix_time"; "unix_time_ms"; "sys_uptime_ms"; "sys_uptime_ns";
  (* ocap phase 1: two checks must never be merged; the authority they read
     changes between them from phase 4 on. *)
  "cap_check_raw";
  (* ocap phase 4: the authority slot is mutable state; every read and write
     is ordered against the others and against the checks. *)
  "cap_layers"; "cap_set_launch"; "cap_save"; "cap_restore"; "cap_push";
  "cap_enter"; "cap_grant_text"; "cap_cwd"; "cap_realpath"; "cap_launch_fail";
      "mock_register"; "mock_lookup";
  (* Task 4b: the C policy reads the slot, the cwd and MARCH_GRANT, and
     sets the launch layers. *)
  "cap_rt_parse"; "cap_rt_admits"; "cap_rt_subset"; "cap_rt_frame_layer";
  "cap_rt_launch_init"; "cap_rt_check_layers"; "cap_rt_check_slow";
  (* Actors / tasks / processes *)
  "send"; "kill"; "actor_stop"; "actor_pid_indices"; "spawn"; "receive";
  "dist_monitor_register"; "actor_terminal_reason"; "dist_monitor_pending"; "dist_monitor_ack"; "dist_monitor_forget_node";
  "task_spawn"; "task_spawn_steal"; "task_spawn_link";
  (* Signal watchers — register/remove a deferred OS-signal handler; self-raise *)
  "signal_watch"; "signal_unwatch"; "signal_raise_self";
  "actor_cast"; "actor_call"; "actor_call_untyped"; "actor_reply"; "actor_reply_untyped"; "actor_abandon"; "actor_reply_retain";
  "actor_send_after"; "actor_cancel_timer";
  (* Process control *)
  "process_exit"; "process_spawn_sync"; "process_spawn_inherit";
  "process_set_env";
  (* Mutable state *)
  "march_set_global"; "vault_set"; "vault_drop"; "vault_update";
  "vault_put_new"; "vault_incr"; "vault_push_capped";
  (* Partial / diverging: integer division and remainder panic on a zero
     divisor (see march_checked_idiv/imod/umod in the runtime), matching the
     interpreter's "<op>: division by zero".  That divergence is observable,
     so DCE/fusion must not eliminate or reorder these even when the result
     is unused — `let _ = int_div(x, 0)` must still trap.  The "/" and "%"
     infix operators trap the same way (march_checked_div_op/mod_op, bare
     "division by zero" / "modulo by zero"); "/" also covers float division,
     which traps on 0.0 via march_checked_fdiv — so it is impure too. *)
  "int_div"; "int_mod"; "int_div_euclid"; "int_mod_euclid";
  "int_div_floor"; "int_mod_floor";
  "/"; "%";
]

(** Builtins not on [impure_builtins] were assumed pure, so a missing entry
    let DCE delete a discarded effect.  [task_await] / [task_await_unwrap]
    were missing: `let _ = task_await(t)` compiled to NO wait at all (the
    interpreter waited), and 74 more effectful builtins -- file and
    directory writes, sockets, task cancellation, process control, vault
    namespaces -- were treated as pure too (found 2026-09-19).  So besides the
    list, a builtin is impure when its FAMILY is effectful ([impure_prefixes]),
    when it writes in place ([impure_suffixes]), or when it is one of
    [impure_named] (diverging, random, capability minting, reads of mutable
    runtime state).  A pure builtin wrongly caught here only loses an
    optimisation; the reverse miscompiles, so the families err wide.
    [pure_exceptions] are the few family members that are plain functions of
    their arguments. *)
let impure_prefixes = [
  "task_"; "tcp_"; "tls_"; "http_"; "file_"; "dir_"; "process_"; "actor_";
  "vault_"; "dist_"; "signal_"; "ws_"; "logger_"; "ring_buf_"; "remote_";
  "diag_";
  "csv_"; "dns_"; "socket_"; "udp_"; "quic_";
  (* handle boxes (ocap phase 2): handle_new mints a resource (two calls with
     the same arguments are two boxes), the rest read or change its state *)
  "handle_";
]

let impure_suffixes = [ "_set"; "_store" ]

let impure_named = [
  (* diverging *)
  "panic"; "panic_"; "todo_"; "unreachable_";
  (* records the next panic's call site: kept, in order, before that call *)
  "__panic_site";
  (* a failed assert's report (diverges); a test's panic header (stored) *)
  "__assert_fail"; "__test_header";
  (* random / time-derived *)
  "uuid_v7"; "uuid_v7_at";
  (* actors, monitors, supervision, capabilities *)
  "monitor"; "demonitor"; "send_checked"; "dynamic_supervisor"; "register_resource";
  "mint_cap"; "revoke_cap"; "run_until_idle"; "worker"; "get_work_pool";
  (* the supervise-block spawn glue's registrations: their Unit result is
     discarded, so as pure EApps (Defun.builtin_names) DCE deleted them and
     no supervisor ever restarted a child *)
  "register_supervisor"; "register_supervisor_child";
  (* reads of mutable runtime state: not to be CSE'd or reordered *)
  "self"; "is_alive"; "mailbox_size"; "mailbox_backlog"; "get_actor_field"; "live_allocs"; "peak_rss_bytes";
  "sched_stat"; "observe_query"; "observe_count_send"; "actor_inspect"; "actor_inspect_store"; "register_actor_inspect"; "epoch_draining"; "epoch_drain"; "epoch_hold_next_spawn"; "epoch_holds"; "reload_request";
  "delivery_origin_set"; "delivery_origin_clear"; "delivery_failed_watch";
  (* control constructs over effectful thunks *)
  "try_finally"; "__try_call"; "__try_call_val"; "tap";
]

let pure_exceptions = [ "http_parse_response"; "http_serialize_request" ]

let has_prefix p s = String.length s >= String.length p && String.sub s 0 (String.length p) = p
let has_suffix x s =
  let n = String.length s and k = String.length x in
  n >= k && String.sub s (n - k) k = x

let is_impure_builtin (base : string) : bool =
  List.mem base impure_builtins
  || List.mem base impure_named
  || (not (List.mem base pure_exceptions)
      && (List.exists (fun p -> has_prefix p base) impure_prefixes
          || List.exists (fun x -> has_suffix x base) impure_suffixes))

module StringSet = Set.Make (String)

(** Core purity check, parameterized by a set of *user-defined* function names
    known to be impure (i.e. they transitively call an impure builtin).

    [is_pure] (the unparameterized form below) passes an empty set, preserving
    the original behavior for callers (fusion / inline) that only ask about
    expressions built from known-pure stdlib combinators.

    DCE must use [is_pure_ext] with the transitive impure-function set: it
    inspects raw call sites such as [EApp(System.put_env, …)] whose impurity is
    invisible at the call site — only the callee body reveals it. Treating such
    a binding as pure would let DCE delete observable side effects (e.g. the
    [setenv] performed by [System.put_env]). *)
let rec is_pure_ext (impure_fns : StringSet.t) : Tir.expr -> bool = function
  | Tir.EAtom _                -> true
  | Tir.ETuple _               -> true
  | Tir.ERecord _              -> true
  | Tir.EField _               -> true
  | Tir.EAlloc _               -> true   (* allocation is pure, side-effect-free *)
  | Tir.EStackAlloc _          -> true
  | Tir.EAllocHole _           -> true   (* allocation, hole left zeroed *)
  (* ESetField MUTATES an already-constructed cell.  Treating it as pure
     would let the optimizer duplicate, sink or drop the hole-fill, which is
     the one write that makes a TRMC loop produce its result. *)
  | Tir.ESetField _            -> false
  | Tir.EIncRC _ | Tir.EDecRC _ | Tir.EFree _ | Tir.EReuse _
  | Tir.EAtomicIncRC _ | Tir.EAtomicDecRC _ -> false
  | Tir.EApp (f, _)            ->
    (* Monomorphization rewrites builtin/stdlib calls to specialized names
       (e.g. "println" -> "println$String" via Tir_names.specialize_mangle),
       so match against the specialization-stripped base name, not the raw
       call-site name — an exact match here would silently reclassify every
       specialized impure builtin as pure. *)
    let base = Tir_names.strip_specialization_suffix f.Tir.v_name in
    not (is_impure_builtin base)
    && not (StringSet.mem f.Tir.v_name impure_fns)
    && not (StringSet.mem base impure_fns)
  | Tir.ECallPtr _             -> false  (* indirect call — unknown target *)
  | Tir.ELet (_, rhs, body)    -> is_pure_ext impure_fns rhs && is_pure_ext impure_fns body
  | Tir.ELetRec (fns, body)    ->
    List.for_all (fun fd -> is_pure_ext impure_fns fd.Tir.fn_body) fns
    && is_pure_ext impure_fns body
  | Tir.ECase (_, branches, default) ->
    List.for_all (fun b -> is_pure_ext impure_fns b.Tir.br_body) branches
    && Option.fold ~none:true ~some:(is_pure_ext impure_fns) default
  | Tir.EUpdate _              -> true
  | Tir.ESeq (e1, e2)          -> is_pure_ext impure_fns e1 && is_pure_ext impure_fns e2

(** Backward-compatible purity check assuming no user-defined function is known
    to be impure. Safe for callers reasoning only about builtin-based
    expressions (fusion, inline). *)
let is_pure (e : Tir.expr) : bool = is_pure_ext StringSet.empty e

(** Compute the set of top-level function names that are *impure*: those whose
    body either contains an [ECallPtr] / RC op, calls an impure builtin, or
    (transitively) calls another impure top-level function. Computed as a
    fixed point over the module's call graph. Functions whose definitions are
    not in the module (e.g. true builtins) are handled via [impure_builtins]. *)
let impure_fns_of_module (m : Tir.tir_module) : StringSet.t =
  let defined =
    List.fold_left (fun acc fd -> StringSet.add fd.Tir.fn_name acc)
      StringSet.empty m.Tir.tm_fns in
  let rec fixpoint impure =
    let impure' =
      List.fold_left (fun acc fd ->
        if StringSet.mem fd.Tir.fn_name acc then acc
        else if not (is_pure_ext acc fd.Tir.fn_body) then
          StringSet.add fd.Tir.fn_name acc
        else acc
      ) impure m.Tir.tm_fns
    in
    if StringSet.cardinal impure' = StringSet.cardinal impure then impure'
    else fixpoint impure'
  in
  (* Restrict the result to defined functions; builtin impurity is already
     covered by [impure_builtins] in [is_pure_ext]. *)
  StringSet.inter (fixpoint StringSet.empty) defined
