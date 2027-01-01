(** Interpreter runtime state and value-rendering helpers shared by the
    evaluator, the builtin table, and the protocol runtimes.

    This module holds the interpreter's mutable world: the vault (ETS-like)
    tables, the actor and supervisor registries, the logger, the process and
    monitor id counters. [Eval] [include]s it and [Eval_builtins],
    [Eval_net] and [Eval_prim] [open] it, so nearly all of it is genuinely
    shared — 72 of the 82 values it used to export have a caller elsewhere.

    What is now private is the supervision machinery's internals: the three
    restart strategies ([one_for_one_restart], [one_for_all_restart],
    [rest_for_one_restart]), the two supervisor notifications
    ([notify_supervisor], [notify_dyn_supervisor]), the [monitor_down_*]
    message constructors, [fresh_monitor_id], [capture_reg_names_pending] and
    [march_hash_mask]. Those run *inside* a crash cascade and read state that is
    half-torn-down while they do; the supported entry points are
    [crash_actor] / [crash_actor_with_reason], which drive them in the right
    order. *)

open Eval_types

(** {1 Vault — sharded in-memory key-value tables} *)

val vault_num_stripes : int

type vault_row = { vr_value : value; vr_expiry : float option }
type vault_shard = { vs_data : (string, vault_row) Hashtbl.t; vs_mutex : Mutex.t }

type vault_table = {
  vt_id : int;
  vt_name : string;
  vt_element_type : string option;
  vt_shards : vault_shard array;
}

val vault_make_table : ?element_type:string -> int -> string -> vault_table
val vault_registry : (int, vault_table) Hashtbl.t
val vault_name_registry : (string * bool, int) Hashtbl.t
val vault_next_id : int ref
val vault_row_live : vault_row -> bool
val vault_decode_key : string -> value
val vault_key_of_value : value -> string
val vault_closed : (int, unit) Hashtbl.t
val vault_lookup : int -> vault_table
val vault_shard_for : string -> vault_shard array -> vault_shard

(** {1 Value rendering} *)

val is_list_value : value -> bool
val list_elems : value list -> value -> value list
val display_tag : string -> string

(** A record's fields in display order: sorted by field name, the order the
    compiled backend lays them out in. *)
val sorted_record_fields : (string * 'a) list -> (string * 'a) list

(** The interpreter's Float rendering: [Stdlib.string_of_float], except that
    any NaN is ["nan"] (libc prints a sign-bit-set one as ["-nan"]).  Exported
    so that every module that opens [Eval_runtime] ([Eval_builtins],
    [Eval_net]) shadows [Stdlib.string_of_float] with it, not just this file. *)
val string_of_float : float -> string

val value_to_string : value -> string
val value_display : value -> string
val show_dispatch : value -> string
val type_name_of_value : value -> string option
val ctor_qualified_type_tbl : (string, string) Hashtbl.t
val ambiguous_ctor_tags : (string, unit) Hashtbl.t

(* (bare type name, arity) per constructor tag, one binding per declaring
   type; [type_name_of_value] narrows an ambiguous tag by the value's arity. *)
val ctor_arity_tbl : (string, string * int) Hashtbl.t
val dispatch_type_name_of_value : value -> string option
val find_impl_for : string -> value -> string -> value option
val tuple_compare : value list -> value list -> int option

(** `==`: the value's Eq impl, else structural; a tuple componentwise. *)
val eq_value : value -> value -> bool
val type_tag_of : value -> string option

(** {1 Actors, supervision and monitors} *)

type monitor_down_reason = Normal | Killed | Crash of string

(** ocap phase 4: the interpreter's run-time authority slot (a
    [List(Authority.Layer)], [Nil] when empty), re-exported by
    [Eval_builtins], and [k ()] run with it set to an actor's authority,
    restored afterwards. *)
val cap_nil : value
val cap_slot : value ref

(** The mock registry (ocap phase 7): [mock_register h] keeps a `mock`
    block's handler record and returns its id; [mock_lookup id] reads it. *)
type mock_shape = Mock_value | Mock_unit | Mock_args
    (** A value-typed operation ([process_cwd]), a zero-argument one, or one
        taking arguments. *)
type mock_op = { mo_kind : string; mo_target : March_caps.Mock_target.t; mo_shape : mock_shape }

val mock_ops : (string, mock_op) Hashtbl.t
(** The interceptable builtins of a test build, filled by the driver; empty
    outside one. *)

val mock_fns : (value * value) option ref
(** [Authority.mock_for] and [Authority.mock_fallthrough], set when the
    first [mock] block is entered. *)

val mock_register : value -> int
val mock_lookup : int -> value
val with_actor_authority : value -> (unit -> 'a) -> 'a

(** ocap phase 6: the authority an actor of this definition is spawned under (the
    spawner's, intersected with the grant for a granted package's actor).
    [Eval] installs it; the default is the spawner's authority. *)
val spawn_authority_hook : (March_ast.Ast.actor_def -> value) ref

type actor_inst = {
  ai_name : string;
  ai_def : March_ast.Ast.actor_def;
  ai_env_ref : env ref;
  ai_authority : value;
  ai_init_args : value list;
  mutable ai_state : value;
  mutable ai_alive : bool;
  mutable ai_terminal_reason : monitor_down_reason;
  mutable ai_monitors : (int * int) list;
  mutable ai_mailbox : value Queue.t;
  mutable ai_draining : bool;
  mutable ai_self_stop : float option option;
  (** [Some deadline] while a self-stopped actor works off its queue; see the
      .ml. *)
  mutable ai_blocked : bool;
  mutable ai_supervisor : int option;
  mutable ai_restart_count : (float * int) list;
  mutable ai_epoch : int;
  mutable ai_resources : (string * (unit -> unit)) list;
  mutable ai_linear_values : (value * value) list;
  mutable ai_mbox_limit : int;
  mutable ai_mbox_policy : int;
  mutable ai_slices   : int;
  mutable ai_msgs_in  : int;
  mutable ai_msgs_out : int;
}

val actor_defs_tbl : (string, March_ast.Ast.actor_def * env ref) Hashtbl.t
val find_actor_def : string -> (March_ast.Ast.actor_def * env ref) option
val actor_registry : (int, actor_inst) Hashtbl.t
val pending_timers : timer_entry list ref
val named_registry : (string, int) Hashtbl.t
val reg_names_pending : (int, string list) Hashtbl.t

type dyn_child_entry = {
  dce_pid : int;
  dce_actor_name : string;
  dce_restart : string;
}

type dyn_sup_state = {
  ds_name : string;
  ds_strategy : string;
  ds_max_restarts : int;
  ds_window_secs : int;
  ds_vpid : int;
  mutable ds_children : dyn_child_entry list;
  mutable ds_restart_count : (float * int) list;
}

val dyn_sup_registry : (string, dyn_sup_state) Hashtbl.t
val dyn_sup_vpid_map : (int, string) Hashtbl.t

val eval_actor_init_state : env ref -> March_ast.Ast.actor_def -> string -> value list -> value
(** [eval_actor_init_state env_ref def name args] evaluates [def]'s `init`
    with its `init(...)` parameters (D24) bound to [args]; arity-checked. *)

val spawn_child_actor :
  ?crashed_pid:int option -> ?init_args:value list option -> string -> int -> int

val start_supervised_children : int -> unit
(** [start_supervised_children pid] spawns the children of [pid]'s
    `supervise` block and puts their pids in its state; nothing for an actor
    without one. [spawn_child_actor] calls it, so a child that is itself a
    supervisor has its children, at any depth and after every restart. Call
    it after registering a supervised actor by hand. *)

(** [crash_actor pid reason] tears the actor down and runs whatever
    supervision applies — restart strategy, monitor DOWN messages, resource
    release — in the order the OTP semantics require. Prefer these over the
    private helpers behind them. *)
val crash_actor : int -> string -> unit

val crash_actor_with_reason : int -> string -> monitor_down_reason -> unit

(** Graceful stop: drain the mailbox (up to [timeout_ms]; negative waits
    indefinitely, 0 discards what is queued), then die NORMAL. Stops a
    supervisor's children first, in reverse declaration order. *)
val stop_actor : int -> int -> bool

(** Finish a self-stop once the handler that requested it has returned:
    when the queue is empty (or the deadline passed) run `on_stop` and die
    NORMAL. Called by the scheduler after each handler. *)
val finish_self_stop : int -> unit

(** Set by eval.ml to [run_scheduler]; [stop_actor] pumps it to work the queue
    off. This module is compiled below the scheduler, hence the hook. *)
val drain_hook : (unit -> unit) ref
val mailbox_accepts : actor_inst -> bool
val mailbox_enqueue : actor_inst -> value -> unit

(** Count one message sent by the current actor (observe msgs_out). *)
val count_send : unit -> unit
val dropped_messages_count : int ref
val monitor_actor : watcher_pid:int -> target_pid:int -> int
val demonitor_actor : int -> unit
val register_resource_ocaml : int -> string -> (unit -> unit) -> unit

(** {1 Processes, pids and calls} *)

val next_pid : int ref
val next_monitor_id : int ref
val current_pid : int option ref
val process_registry : (string, int) Hashtbl.t
val pid_to_registry_name : (int, string) Hashtbl.t
val revocation_table : (int * int, unit) Hashtbl.t
val pending_replies : (int, value) Hashtbl.t
val pending_reply_times : (int, float) Hashtbl.t
val next_call_ref : int ref
val open_calls : (int, int * bool) Hashtbl.t

(** Why a call got no answer: stdlib/actor.march's [CallFailure].
    [Call_abandoned None] is the runtime's own abandonment. *)
type call_error =
  | Call_timeout
  | Call_abandoned of string option
  | Call_actor_died
  | Call_not_alive
  | Call_not_found

(** The [CallFailure] value a typed [actor_call] returns in [Err]. *)
val call_error_value : call_error -> value

(** The text the untyped form returns in [Err] ([CallFailure.to_string]). *)
val call_error_text : call_error -> string

val call_failures : (int, call_error) Hashtbl.t
val open_call_fail : int -> call_error -> unit
val open_calls_actor_died : int -> unit
val process_start_time : float
val uptime_ns : unit -> int
val uname_info : (string * string) option Lazy.t
val live_proc_tbl : (int, in_channel * out_channel * int) Hashtbl.t
val live_proc_next_id : int ref

(** Children a released Process box SIGTERMed that had not exited yet. *)
val live_proc_reap : int list ref

(** Reap (waitpid WNOHANG) every pending child that has exited since. *)
val live_proc_reap_sweep : unit -> unit

(** Release a Process box's child: close its streams, SIGTERM it if still
    running, reap it without blocking (march_process_release_handle). *)
val live_proc_release : int -> unit

(** Close live process [id]'s streams and forget it; its pid if it was live. *)
val live_proc_close : int -> int option

(** process_wait_proc's result for a child already reaped (-1000). *)
val process_no_child : int

(** A finished child's exit code: its own, or 128 + n when signal n ended it. *)
val child_exit_code : Unix.process_status -> int

(** Err message of a Process.* spawn builtin for a [Unix_error (err, fn, _)]:
    ["cannot execute <cmd>: <strerror>"] when the command could not be
    executed, the bare message otherwise.  Matches the compiled runtime. *)
val process_spawn_error : string -> string -> Unix.error -> string

(** {1 Declaration tables populated at load time} *)

val impl_tbl : (string * string, value) Hashtbl.t
val ctor_type_tbl : (string, string) Hashtbl.t
val record_type_tbl : (string, string) Hashtbl.t
val ffi_type_decl_tbl : (string, March_ast.Ast.type_def) Hashtbl.t
val protocol_roles_tbl : (string, string list) Hashtbl.t

(** {1 Message tap} *)

val tap_mutex : Mutex.t
val tap_queue : value Queue.t
val tap_push : value -> unit

(** {1 Logger} *)

type log_value =
  | LogStr of string
  | LogInt of int
  | LogFloat of float
  | LogBool of bool
  | LogAtom of string
  | LogNull

val logger_level : int ref
val logger_fields : (string * log_value) list ref
val logger_appenders : (string * value) list ref
val logger_module_levels : (string, int) Hashtbl.t
val log_value_to_string : log_value -> string

(** {1 Captured output}

    When [test_capture_buf] holds a buffer, [capture_write] and friends append
    to it instead of writing to the real fd. This is how the test harness and
    the browser build intercept [print]. *)

val test_capture_buf : Buffer.t option ref
val capture_write : string -> unit
val capture_writeln : string -> unit
val capture_ewriteln : string -> unit

(** {1 Ring buffers} *)

val ring_create : int -> 'a ring
val ring_push : 'a ring -> 'a -> unit
val ring_get : 'a ring -> int -> 'a option
val ring_to_list : value ring -> value
val ring_pop_oldest : 'a ring -> 'a option

(** {1 Interpreter control-flow exceptions} *)

exception Match_failure of string
exception Assert_failure of string
exception BlockedOnReceive

(** {1 Arithmetic and comparison dispatch}

    Each takes the per-type operation and the builtin's name (for the error
    message) and returns the builtin's [value]. *)

(** [true] when the host [int] is narrower than March's 63-bit [Int] (the
    js_of_ocaml browser REPL); then the helpers below raise the host-limit
    error on overflow. [false] on native builds. *)
val narrow_int : bool

(** Raise the "does not fit the browser REPL's Int" error for [op]. *)
val int_overflow : string -> 'a

(** Int `+ - *` and negation: raise "attempt to add with overflow" (etc.)
    when the result leaves the 63-bit range (the host-limit error on a narrow
    host). *)
val int_add : int -> int -> int
val int_sub : int -> int -> int
val int_mul : int -> int -> int
val int_neg : int -> int

(** int_wrapping_add/sub/mul: modulo 2^63 (checked against the host limit on
    a narrow host, which cannot hold the wrapped result). *)
val int_wrapping_add : int -> int -> int
val int_wrapping_sub : int -> int -> int
val int_wrapping_mul : int -> int -> int

(** [int_of_float_checked op f]: [Float.to_int f] for the Float -> Int
    builtin [op], with [f] already rounded.  Panics on NaN and outside
    [-2^62, 2^62); on a narrow host, also raises [int_overflow op] outside the
    host's own Int range. *)
val int_of_float_checked : string -> float -> int

val arith_num :
  (int -> int -> int) -> (float -> float -> float) -> string -> value

val cmp_op :
  (int -> int -> bool) ->
  (float -> float -> bool) ->
  (string -> string -> bool) ->
  (bool -> bool -> bool) ->
  string ->
  value

(** {1 Hashing and sockets} *)

val march_hash_int64 : int64 -> int64
val march_hash_string64 : string -> int64
val recv_timeout_msg : string

val tcp_wait_readable :
  Unix.file_descr -> float option -> [ `Error of string | `Ready | `Timeout ]

(** {1 Program argv override} *)

val program_argv : string list option ref
