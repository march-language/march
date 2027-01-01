(** Interpreter runtime state and value-rendering helpers shared by the
    evaluator, the builtin table, and the protocol runtimes.

    Extracted verbatim from eval.ml — no behavior change.  This module
    exists because eval.ml depends on [Eval_net] / [Eval_builtins], so
    anything those modules need may no longer live in eval.ml. *)

open March_ast.Ast
open Eval_types
open Eval_prim

(** The interpreter's Float rendering, shadowing [Stdlib.string_of_float] for
    this module and every module that opens it.  Stdlib's is [%.12g] through
    the platform libc, which prints a NaN whose sign bit is set as ["-nan"]
    (glibc, x86's default NaN from [inf -. inf]) and an unsigned one as
    ["nan"] (arm64's default NaN).  NaN has no meaningful sign, so every
    backend prints ["nan"]; the C runtime does the same in
    [march_format_float_ocaml] / [logger_float_str] and the JS runtime in
    [march_float_to_string].  [Stdlib.string_of_float] already yields a valid
    float lexeme for every finite value (a bare integer gets a trailing dot),
    so [show] uses it as is: [nan], [inf] and [-inf] stay bare, as in native
    and JS, instead of gaining a [.0]. *)
let string_of_float f =
  if Float.is_nan f then "nan" else Stdlib.string_of_float f

(** Vault: ETS-like in-memory key-value store.
    Each table is identified by an opaque integer handle.

    Concurrency design — sharded hash map with fine-grained locking:
    ─────────────────────────────────────────────────────────────────
    A vault_table is split into [vault_num_stripes] independent shards.
    Each shard is its own Hashtbl guarded by its own Mutex.

    Key → shard mapping: Hashtbl.hash(key_string) mod vault_num_stripes

    Properties:
    • Writes to different shards are fully parallel (no shared state).
    • Writes to the same shard serialize via that shard's Mutex.
    • vault_update reads under the lock, applies [f] outside the lock
      (so [f] may safely call other vault operations without deadlocking),
      then re-acquires the lock to commit. This is "optimistic": a concurrent
      write between the read and the commit would be seen as a lost-update in
      a truly parallel setting. In the cooperative interpreter this never
      happens; in compiled multi-threaded code callers should use explicit
      serialization for true atomicity.
    • vault_size acquires each shard's lock in turn for a consistent snapshot.

    In the cooperative single-threaded interpreter the Mutexes are always
    uncontended (near-zero overhead). They provide correct behavior when
    compiled March code eventually runs on real OS threads. *)

let vault_num_stripes = 16

type vault_row = {
  vr_value  : value;
  vr_expiry : float option;  (** None = permanent; Some t = Unix expiry time *)
}

type vault_shard = {
  vs_data  : (string, vault_row) Hashtbl.t;
  vs_mutex : Mutex.t;
}

type vault_table = {
  vt_id     : int;
  vt_name   : string;
  vt_element_type : string option;
  vt_shards : vault_shard array;  (** vault_num_stripes independent shards *)
}

(** Allocate a fresh vault_table with [vault_num_stripes] empty shards. *)
let vault_make_table ?element_type (id : int) (name : string) : vault_table = {
  vt_id     = id;
  vt_name   = name;
  vt_element_type = element_type;
  vt_shards = Array.init vault_num_stripes (fun _ ->
    { vs_data = Hashtbl.create 16; vs_mutex = Mutex.create () });
}

let vault_registry      : (int, vault_table) Hashtbl.t = Hashtbl.create 8
let vault_name_registry : (string * bool, int) Hashtbl.t     = Hashtbl.create 8
let vault_next_id       : int ref = ref 0

(** Detect whether a VCon chain is a March list (Nil / Cons(h, t)). *)
let rec is_list_value = function
  | VCon ("Nil", []) -> true
  | VCon ("Cons", [_; t]) -> is_list_value t
  | _ -> false

let rec list_elems acc = function
  | VCon ("Nil", []) -> List.rev acc
  | VCon ("Cons", [h; t]) -> list_elems (h :: acc) t
  | v -> List.rev (v :: acc)  (* improper list — shouldn't happen *)

(** The user-facing display name for a [VCon]'s tag: strips any collision
    qualification (e.g. "DcA.Thing.Shared" -> "Shared") down to the bare
    ctor name a March programmer actually wrote, the same way [ECon]
    evaluation already strips an explicit `Type.Ctor` qualifier (e.g.
    `Result.Ok`) before ever constructing the value. A bare (non-colliding)
    tag has no '.' and is returned unchanged — byte-identical to before
    collision-qualified tags existed. Show/print output must never leak the
    internal qualified identity; only [==]/pattern-match/dispatch consult
    the raw (possibly-qualified) tag. *)
let display_tag (tag : string) : string =
  match String.rindex_opt tag '.' with
  | Some i -> String.sub tag (i + 1) (String.length tag - i - 1)
  | None -> tag

(** A record's fields in display order: sorted by field name (stable). *)
let sorted_record_fields (fields : (string * 'a) list) : (string * 'a) list =
  List.stable_sort (fun (a, _) (b, _) -> String.compare a b) fields

let rec value_to_string v =
  match v with
  | VInt n    -> string_of_int n
  | VFloat f  ->
    string_of_float f
  (* Not [String.escaped], which spelled every byte >= 0x80 as a decimal
     escape ("caf\195\169"): the test report's quoting, which leaves UTF-8
     text readable and escapes only quotes, backslashes and control bytes. *)
  | VString s -> March_errors.Test_report.quote s
  | VBool b   -> string_of_bool b
  | VAtom a   -> ":" ^ a
  | VUnit     -> "()"
  | VTuple vs ->
    "(" ^ String.concat ", " (List.map value_to_string vs) ^ ")"
  | VRecord fields ->
    (* Fields print sorted by name, whatever order the literal wrote them in:
       compiled code lays a record out sorted by field name and has no other
       order to recover, so this is the only order both backends can agree
       on, and two values of one type no longer print differently.
       specs/progress/2026-10-11-record-print-order-and-anon-record-show.md *)
    "{ " ^ String.concat ", "
      (List.map (fun (k, v) -> k ^ ": " ^ value_to_string v)
         (sorted_record_fields fields))
    ^ " }"
  | VCon ("Nil", []) -> "[]"
  | VCon ("Cons", _) as v when is_list_value v ->
    "[" ^ String.concat ", " (List.map value_to_string (list_elems [] v)) ^ "]"
  | VCon (tag, []) -> display_tag tag
  | VCon (tag, args) ->
    display_tag tag ^ "(" ^ String.concat ", " (List.map value_to_string args) ^ ")"
  | VClosure _  -> "<fn>"
  | VBuiltin (n, _) ->
    let is_rec = String.length n >= 5 && String.sub n 0 5 = "<rec:" in
    if is_rec then "<fn>" else "<builtin:" ^ n ^ ">"
  | VPid pid -> "Pid(" ^ string_of_int pid ^ ")"
  | VTask id -> Printf.sprintf "<task:%d>" id
  | VCancelToken r -> Printf.sprintf "<cancel_token:%s>" (if !r then "cancelled" else "active")
  | VTimerRef t -> Printf.sprintf "<timer_ref:%s>" (if t.tt_cancelled then "cancelled" else "pending")
  | VWorkPool -> "<work_pool>"
  | VCap (pid, epoch) -> Printf.sprintf "Cap(%d, epoch=%d)" pid epoch
  | VActorId pid -> Printf.sprintf "ActorId(%d)" pid
  | VChan ce ->
    Printf.sprintf "Chan(%s#%d, %s)" ce.ce_proto ce.ce_id ce.ce_role
  | VMChan me ->
    Printf.sprintf "MChan(%s#%d, %s)" me.me_proto me.me_id me.me_role
  | VForeign (lib, sym, _, _, _) ->
    Printf.sprintf "<foreign:%s:%s>" lib sym
  | VMultiarity variants ->
    let arities = List.map (fun (a, _) -> string_of_int a) variants in
    Printf.sprintf "<fn/%s>" (String.concat "|" arities)
  | VNativeIntArr a ->
    let n = Array.length a in
    if n <= 8 then
      "NativeIntArr[" ^ String.concat ", " (Array.to_list (Array.map string_of_int a)) ^ "]"
    else
      Printf.sprintf "NativeIntArr(%d)[%s, ...]" n
        (String.concat ", " (List.init 4 (fun i -> string_of_int a.(i))))
  | VNativeFloatArr a ->
    let n = Array.length a in
    let fmt = string_of_float in
    if n <= 8 then
      "NativeFloatArr[" ^ String.concat ", " (Array.to_list (Array.map fmt a)) ^ "]"
    else
      Printf.sprintf "NativeFloatArr(%d)[%s, ...]" n
        (String.concat ", " (List.init 4 (fun i -> fmt a.(i))))
  | VNativeF32Arr a ->
    let n = Array.length a in
    let fmt = string_of_float in
    if n <= 8 then
      "NativeF32Arr[" ^ String.concat ", " (Array.to_list (Array.map fmt a)) ^ "]"
    else
      Printf.sprintf "NativeF32Arr(%d)[%s, ...]" n
        (String.concat ", " (List.init 4 (fun i -> fmt a.(i))))
  | VNativeI32Arr a ->
    let n = Array.length a in
    if n <= 8 then
      "NativeI32Arr[" ^ String.concat ", " (Array.to_list (Array.map string_of_int a)) ^ "]"
    else
      Printf.sprintf "NativeI32Arr(%d)[%s, ...]" n
        (String.concat ", " (List.init 4 (fun i -> string_of_int a.(i))))
  | VNativeU8Arr a ->
    let n = Array.length a in
    if n <= 8 then
      "NativeU8Arr[" ^ String.concat ", " (Array.to_list (Array.map string_of_int a)) ^ "]"
    else
      Printf.sprintf "NativeU8Arr(%d)[%s, ...]" n
        (String.concat ", " (List.init 4 (fun i -> string_of_int a.(i))))
  | VF32x4 a ->
    let fmt = string_of_float in
    "F32x4[" ^ String.concat ", " (Array.to_list (Array.map fmt a)) ^ "]"
  | VF64x2 a ->
    let fmt = string_of_float in
    "F64x2[" ^ String.concat ", " (Array.to_list (Array.map fmt a)) ^ "]"
  | VI32x4 a ->
    "I32x4[" ^ String.concat ", " (Array.to_list (Array.map string_of_int a)) ^ "]"
  | VI64x2 a ->
    "I64x2[" ^ String.concat ", " (Array.to_list (Array.map Int64.to_string a)) ^ "]"
  | VU8x16 a ->
    "U8x16[" ^ String.concat ", " (Array.to_list (Array.map string_of_int a)) ^ "]"
  | VTypedArray arr ->
    let elems = Array.to_list arr in
    "[|" ^ String.concat ", " (List.map value_to_string elems) ^ "|]"
  | VVaultHandle id ->
    (match Hashtbl.find_opt vault_registry id with
     | Some t -> Printf.sprintf "Vault(\"%s\"#%d)" t.vt_name id
     | None   -> Printf.sprintf "Vault(#%d)" id)
  | VRingBuf r ->
    Printf.sprintf "RingBuf(size=%d, cap=%d)" r.rb_size r.rb_cap
  | VResource _ -> "#<resource>"
  | VScopeTable _ -> "#<scope>"
  | VHandle c -> Eval_handle.to_string c


(* ── Moved verbatim from eval.ml (Task 1.3) so that eval_builtins.ml
   can see them: eval.ml now depends on Eval_builtins, so the builtin
   table's helpers and the runtime state they close over may no longer
   live in eval.ml.  Order of definitions is unchanged. ── *)

type monitor_down_reason = Normal | Killed | Crash of string

(* ocap phase 4: the interpreter's authority slot ([Eval_builtins] re-exports
   it, with the builtins over it).  Here so the actor machinery below can
   run each actor's handlers, on_stop and restarts under the authority it
   was spawned under ([with_actor_authority]). *)
let cap_nil = VCon ("Nil", [])
let cap_slot : value ref = ref cap_nil

(* The mock registry (ocap phase 7; the C runtime's march_mock_register):
   a `mock` block's handler record, named in its layer ByMock(id). Kept
   for the life of the run, as natively. *)
(* The interceptable builtins of a test build (ocap phase 7), filled by the
   driver from Io_ops_gen: name -> its capability, target and call shape.
   Empty outside a test build, so nothing is intercepted. *)
type mock_shape = Mock_value | Mock_unit | Mock_args
type mock_op = { mo_kind : string; mo_target : March_caps.Mock_target.t; mo_shape : mock_shape }
let mock_ops : (string, mock_op) Hashtbl.t = Hashtbl.create 64
(* Authority.mock_for and Authority.mock_fallthrough, looked up when the
   first `mock` block is entered; until then no mock can be in force. *)
let mock_fns : (value * value) option ref = ref None
let mock_tab : value list ref = ref []
let mock_count = ref 0
let mock_register (h : value) : int =
  mock_tab := h :: !mock_tab;
  incr mock_count;
  !mock_count - 1
let mock_lookup (id : int) : value =
  List.nth !mock_tab (!mock_count - 1 - id)

(** [k ()] with the slot set to [auth], restored afterwards (also when [k]
    raises).  The interpreter runs every actor handler on the one OCaml
    stack, nested inside whatever is in force (a send from main, an
    Actor.call pumping the scheduler from inside a frame), so the authority
    an actor runs under must be installed around each step: the compiled
    runtime's per-proc slot (runtime/march_runtime.c, actor_install_auth). *)
let with_actor_authority (auth : value) (k : unit -> 'a) : 'a =
  let saved = !cap_slot in
  if saved == auth then k ()
  else begin
    cap_slot := auth;
    match k () with
    | v -> cap_slot := saved; v
    | exception e -> cap_slot := saved; raise e
  end

(** The authority an actor of definition [def] is spawned under (ocap phase 6:
    for a granted package's actor, the spawner's intersected with the grant;
    [Eval.spawn_authority] sets it).  The spawner's, until the evaluator
    installs it. *)
let spawn_authority_hook : (actor_def -> value) ref = ref (fun _ -> !cap_slot)

type actor_inst = {
  ai_name    : string;           (** Actor type name, e.g. "Counter" *)
  ai_def     : actor_def;
  ai_env_ref : env ref;         (** Module environment at spawn time *)
  ai_authority : value;
  (** ocap phase 4: the run-time authority this actor runs under for life
      (design §7), the slot value in force where it was FIRST spawned
      ([Nil]: the launch authority).  A restart copies it from the
      incarnation it replaces, never from where the restart runs. *)
  ai_init_args : value list;
  (** The `init` arguments this incarnation was spawned with (D24), in
      declaration order; [] for an actor with the bare `init { … }`.  A
      supervisor restart re-supplies them verbatim to the replacement, the
      interpreter's mirror of the argument the compiled runtime holds beside
      the child's respawn closure. *)
  mutable ai_state    : value;
  mutable ai_alive    : bool;
  mutable ai_terminal_reason : monitor_down_reason;
  (* Phase 1: supervision infrastructure *)
  mutable ai_monitors : (int * int) list;   (** (monitor_ref, watcher_pid) pairs *)
  mutable ai_mailbox  : value Queue.t;      (** pending Down/Crashed messages *)
  (* Phase 2: supervisor support *)
  mutable ai_draining : bool;
  (** Graceful shutdown (actor_stop): the actor is finishing its queued
      messages and accepting no new ones. Parity with the compiled runtime's
      march_actor_meta.draining. *)
  mutable ai_self_stop : float option option;
  (** [Some deadline] while an actor that stopped ITSELF (Actor.stop(self, t)
      from its own handler) is still working off its queue: [stop_actor]
      cannot drain inline from inside the handler that is running, so the
      scheduler finishes the job ([finish_self_stop]) once that handler has
      returned — the compiled runtime's behaviour, where a self-stop marks
      draining and the receive loop does the rest. The deadline is absolute
      Unix ms; [None] inside means no deadline. *)
  mutable ai_blocked : bool;
  (** The handler for the message at the FRONT of the mailbox called
      `receive()` on an empty mailbox and was abandoned; the scheduler put
      that message back and retries the handler from its start.  It retries
      only once a message has arrived behind it: retrying on every pass
      re-ran the handler's effects before the receive (a `send`) forever, so
      the scheduler never went idle
      (specs/progress/2026-11-24-interp-send-then-nested-receive-stop-hangs.md).
      Cleared when a handler returns. *)
  mutable ai_supervisor : int option;        (** pid of supervising actor, if any *)
  mutable ai_restart_count : (float * int) list; (** (timestamp, count) restart history *)
  (* Phase 3: epoch-based capability tracking *)
  mutable ai_epoch    : int;                 (** monotonically increasing restart epoch *)
  (* Phase 6a: OS resource cleanup *)
  mutable ai_resources : (string * (unit -> unit)) list;
  (** Named cleanup thunks acquired in order, cleaned in reverse on crash. *)
  (* Phase 6b: linear value drop handlers *)
  mutable ai_linear_values : (value * value) list;
  (** Linear values owned by this actor: (value, drop_fn) pairs in acquisition order.
      drop_fn is a March callable (VClosure or VBuiltin) : value -> value.
      Walked in reverse and called at crash time (Phase 6b). *)
  (* Task 9: bounded mailboxes — Actor.set_queue_limit surface.
     mbox_limit <= 0 means unbounded (default). mbox_policy: 0 unbounded,
     1 drop_new, 2 drop_old, 3 block (the interpreter's single-threaded
     eager scheduler cannot park a sender without deadlocking, so block is
     treated as unbounded here — see stdlib/actor.march's doc string). *)
  mutable ai_mbox_limit  : int;
  mutable ai_mbox_policy : int;
  (* Observe counters (R2 of the observe plan), the compiled runtime's
     march_proc slices / msgs_in / msgs_out: handler runs, messages the
     scheduler handed it, messages it sent that were enqueued. *)
  mutable ai_slices   : int;
  mutable ai_msgs_in  : int;
  mutable ai_msgs_out : int;
}

(** Actor definitions registered by [DActor] — reset per module eval. *)
let actor_defs_tbl : (string, actor_def * env ref) Hashtbl.t = Hashtbl.create 8

(** The actor a program calls [name].  The table has each actor's short name
    and its full path ([Lib.C.Counter]); inside [Lib] it is written
    [C.Counter], so a dotted name also finds the one path that ends in it. *)
let find_actor_def (name : string) : (actor_def * env ref) option =
  match Hashtbl.find_opt actor_defs_tbl name with
  | Some _ as found -> found
  | None when String.contains name '.' ->
    let suffix = "." ^ name in
    (match Hashtbl.fold (fun k d acc ->
         if String.ends_with ~suffix k then d :: acc else acc) actor_defs_tbl [] with
     | [ d ] -> Some d
     | _ -> None)
  | None -> None

(** Live actor instances — reset per module eval. *)
let actor_registry  : (int, actor_inst) Hashtbl.t = Hashtbl.create 16

(** Pending [send_after] timers (specs/progress/2026-08-12-language-level-
    timers.md) — reset per module eval, same lifecycle as [actor_registry].
    Serviced by [timer_service_tick]. *)
let pending_timers : timer_entry list ref = ref []

(** Named registry (Task 4): name -> pid, mirroring the runtime's
    march_actor_register/unregister/whereis/registered C API. Reset per
    module eval, same lifecycle as [actor_registry]. Semantics matched to
    the C side: register fails if the name is held by a LIVE actor or if
    the registering actor is itself dead; whereis re-checks [ai_alive] at
    lookup time (a stale entry for a dead actor resolves to None) rather
    than requiring proactive cleanup on death. *)
let named_registry  : (string, int) Hashtbl.t = Hashtbl.create 16

(** Registry carry-forward stash: pid of a dying actor -> the names it held
    in [named_registry] at the moment of death. Mirrors the runtime's
    [march_actor_meta.reg_names_pending] (see
    runtime/march_runtime.c:capture_reg_names_pending), keyed by pid rather
    than hung off a meta record because the interpreter has no per-actor
    meta that outlives the instance — pids are handed out monotonically from
    [next_pid] and never reused, so a pid key is as stable as the C side's
    never-freed meta.

    Populated by [capture_reg_names_pending] and consumed exactly once by
    [spawn_child_actor] when it replaces that pid. An entry left behind
    (actor died supervised but the supervisor gave up rather than
    respawning, e.g. max_restarts exceeded) is inert: nothing reads it, and
    it dies with the table on the next module eval. *)
let reg_names_pending : (int, string list) Hashtbl.t = Hashtbl.create 8

(** Snapshot [pid]'s registered names into [reg_names_pending] so a restart
    can re-establish them on the replacement, before [crash_actor] drops
    them from [named_registry].

    Two call sites, matching the runtime's two:
      - [crash_actor], for an actor dying with [ai_supervisor] still set;
      - [one_for_all_restart] / [rest_for_one_restart], explicitly, for each
        LIVE SIBLING they are about to kill and respawn. Those two set
        [ci.ai_supervisor <- None] before crashing the sibling — solely to
        stop [crash_actor] re-entering [notify_supervisor] for it — so by
        the time [crash_actor] runs, its own supervisor gate is already
        false. Gating capture on the supervisor field ALONE therefore drops
        every batch-restarted sibling's names, even though the sibling is
        unconditionally respawned a few lines later. That exact bug shipped
        on the compiled side and was caught in review; test/native/
        actor_registry_restart_batch.march is its regression test.

    Guards an existing stash rather than overwriting it, mirroring the C
    side: no current caller can run twice for one pid, but a future one
    doing so should not lose the first snapshot. *)
let capture_reg_names_pending (pid : int) : unit =
  if not (Hashtbl.mem reg_names_pending pid) then begin
    let names =
      Hashtbl.fold (fun name owner acc -> if owner = pid then name :: acc else acc)
        named_registry []
    in
    if names <> [] then Hashtbl.replace reg_names_pending pid names
  end

(* ------------------------------------------------------------------ *)
(* Dynamic Supervisor state                                            *)
(* ------------------------------------------------------------------ *)

(** One child entry inside a dynamic supervisor. *)
type dyn_child_entry = {
  dce_pid        : int;
  dce_actor_name : string;
  dce_restart    : string;  (** "permanent" | "transient" | "temporary" *)
}

(** Runtime state for a dynamic supervisor (no static actor_def). *)
type dyn_sup_state = {
  ds_name           : string;  (** atom name, e.g. "connections" *)
  ds_strategy       : string;  (** "one_for_one" (only strategy supported now) *)
  ds_max_restarts   : int;
  ds_window_secs    : int;
  ds_vpid           : int;     (** negative virtual pid used as ai_supervisor *)
  mutable ds_children      : dyn_child_entry list;
  mutable ds_restart_count : (float * int) list;
}

(** Dynamic supervisor registry: atom name → state. Reset per module eval. *)
let dyn_sup_registry   : (string, dyn_sup_state) Hashtbl.t = Hashtbl.create 4

(** Virtual-pid → atom name mapping (for crash_actor dispatch). *)
let dyn_sup_vpid_map   : (int, string) Hashtbl.t = Hashtbl.create 4

(** Live-process registry for Process.spawn (async, non-blocking).
    Maps an opaque integer id → (in_channel, out_channel, pid). *)
let live_proc_tbl : (int, in_channel * out_channel * int) Hashtbl.t = Hashtbl.create 8

let live_proc_next_id : int ref = ref 0

(** Children whose Process box was released (dropped or closed) without
    wait_proc and that had not exited yet: reaped without blocking by the
    next spawn or release, so they do not stay zombies.  The interpreter's
    twin of runtime/march_runtime.c's live_proc_reap list. *)
let live_proc_reap : int list ref = ref []

let live_proc_reap_sweep () : unit =
  let pending = !live_proc_reap in
  live_proc_reap := [];
  let running =
    List.filter (fun pid ->
        match Unix.waitpid [Unix.WNOHANG] pid with
        | (0, _) -> true
        | _ -> false
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> true
        | exception Unix.Unix_error _ -> false)
      pending
  in
  (* A finaliser may have appended while we swept. *)
  live_proc_reap := running @ !live_proc_reap

(** Close the streams of live process [id] and forget it; its pid, or
    [None] when wait_proc (or a release) already did (live_proc_close_slot). *)
let live_proc_close (id : int) : int option =
  match Hashtbl.find_opt live_proc_tbl id with
  | Some (ic, oc, pid) ->
    (try close_in_noerr ic with _ -> ());
    (try close_out_noerr oc with _ -> ());
    Hashtbl.remove live_proc_tbl id;
    Some pid
  | None -> None

(** True once [pid] is reaped (or not our child any more), false while it
    runs; retried on EINTR, which never counts as exited. *)
let rec live_proc_reaped_nohang (pid : int) : bool =
  match Unix.waitpid [Unix.WNOHANG] pid with
  | (0, _) -> false
  | _ -> true
  | exception Unix.Unix_error (Unix.EINTR, _, _) -> live_proc_reaped_nohang pid
  | exception Unix.Unix_error _ -> true

(** Release a Process box's child (march_process_release_handle): close its
    streams as wait_proc does; a child still running gets SIGTERM, then
    SIGKILL if it is still running right after; one not exited even then is
    reaped by the next spawn or release.  An id wait_proc already removed is
    a no-op: that child is reaped and its pid may belong to another process. *)
let live_proc_release (id : int) : unit =
  (match live_proc_close id with
   | Some pid when not (live_proc_reaped_nohang pid) ->
     (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
     if not (live_proc_reaped_nohang pid) then begin
       (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
       if not (live_proc_reaped_nohang pid) then
         live_proc_reap := pid :: !live_proc_reap
     end
   | _ -> ());
  live_proc_reap_sweep ()

(** What process_wait_proc returns when the child was already reaped (a
    racing wait_proc): MARCH_PROCESS_NO_CHILD, outside 0..255 and the
    negative signal values; Process.wait_proc maps it to Err(Closed). *)
let process_no_child = -1000

(** A finished child's exit code: its own, or 128 + n when signal n ended it, as
    a shell reports it (the runtime's [child_exit_code] is the same).  OCaml
    names the signals it knows with negative numbers of its own.  These have one
    number on Linux and on macOS; any other signal OCaml knows is reported as
    128. *)
let child_exit_code (status : Unix.process_status) : int =
  let posix_signal n =
    if n > 0 then n
    else if n = Sys.sighup then 1 else if n = Sys.sigint then 2
    else if n = Sys.sigquit then 3 else if n = Sys.sigill then 4
    else if n = Sys.sigtrap then 5 else if n = Sys.sigabrt then 6
    else if n = Sys.sigfpe then 8 else if n = Sys.sigkill then 9
    else if n = Sys.sigsegv then 11 else if n = Sys.sigpipe then 13
    else if n = Sys.sigalrm then 14 else if n = Sys.sigterm then 15
    else 0
  in
  match status with
  | Unix.WEXITED n -> n
  | Unix.WSIGNALED n | Unix.WSTOPPED n -> 128 + posix_signal n

(** The Err message of a Process.* spawn builtin for a [Unix_error] raised
    by function [fn].  A command that cannot be executed (not found, not
    executable) is "cannot execute <cmd>: <strerror>", the same text the
    compiled runtime builds from posix_spawnp's return value; any other OS
    error (a failed pipe) is its bare message. *)
let process_spawn_error (cmd : string) (fn : string) (err : Unix.error) : string =
  match fn with
  | "create_process" | "open_process_args" | "open_process_args_in"
  | "execv" | "execvp" | "execve" | "execvpe" ->
    "cannot execute " ^ cmd ^ ": " ^ Unix.error_message err
  | _ -> Unix.error_message err

(** Monotonic start time for sys_uptime_ms calculations. *)
let process_start_time : float = Unix.gettimeofday ()

(** Nanoseconds since the process started, for [sys_uptime_ns].  The clock
    underneath has steps of about a microsecond, and somebody can set it back:
    the answer is then the last one again, never less. *)
let uptime_ns : unit -> int =
  let last = Atomic.make 0 in
  let rec go now =
    let seen = Atomic.get last in
    if now <= seen then seen
    else if Atomic.compare_and_set last seen now then now
    else go now
  in
  fun () -> go (int_of_float ((Unix.gettimeofday () -. process_start_time) *. 1e9))

(** Cached uname output for sys_os / sys_arch: (os_name, arch_name). *)
let uname_info : (string * string) option Lazy.t = lazy (
  try
    let ic = Unix.open_process_in "uname -sm 2>/dev/null" in
    let s = (try input_line ic with End_of_file -> "") in
    let _ = Unix.close_process_in ic in
    match String.split_on_char ' ' (String.trim s) with
    | [os; arch] -> Some (String.lowercase_ascii os, String.lowercase_ascii arch)
    | _ -> None
  with _ -> None)

(** True if a row is still live (not expired). *)
let vault_row_live (row : vault_row) : bool =
  match row.vr_expiry with
  | None   -> true
  | Some t -> Unix.gettimeofday () < t

(** Interface implementation table — maps (iface_name, type_name) to the method value.
    Populated when [eval_decl] processes [DImpl] nodes.
    Reset per module eval via [reset_scheduler_state]. *)
let impl_tbl : (string * string, value) Hashtbl.t = Hashtbl.create 8

(** Constructor → type name mapping.
    Maps each data constructor name (e.g. "Red") to its declaring type (e.g. "Color").
    Populated when [eval_decl] processes [DType] nodes.
    Used by [==] and interface method dispatch to look up Eq/Ord/Hash/Show impls. *)
let ctor_type_tbl : (string, string) Hashtbl.t = Hashtbl.create 16

(** Record field-set → type name mapping.
    Maps a canonical key (sorted, comma-joined field names) to the declaring type name.
    Populated when [eval_decl] processes [DType] nodes with [TDRecord].
    Used by Json derive dispatch to identify record types at runtime. *)
let record_type_tbl : (string, string) Hashtbl.t = Hashtbl.create 8

(** Type name → type definition mapping for FFI marshalling.
    Populated when [eval_decl] processes [DType] nodes.
    Used by ffi_marshal_field/unmarshal to look up record fields and ctor args. *)
let ffi_type_decl_tbl : (string, March_ast.Ast.type_def) Hashtbl.t = Hashtbl.create 16

(** Protocol → sorted role list mapping.
    Populated when [eval_decl] processes [DProtocol] nodes.
    Used by [MPST.new] to know how many endpoints to create and their names. *)
let protocol_roles_tbl : (string, string list) Hashtbl.t = Hashtbl.create 8

(** The global tap queue.  Threads push values here via [tap]; the REPL
    drains it after each expression evaluation to display tapped values. *)
let tap_mutex : Mutex.t = Mutex.create ()

let tap_queue : value Queue.t = Queue.create ()

(** Push [v] onto the tap bus.  Thread-safe: may be called from actor threads. *)
let tap_push (v : value) : unit =
  Mutex.lock tap_mutex;
  Queue.push v tap_queue;
  Mutex.unlock tap_mutex

let next_pid        : int ref = ref 0

let next_monitor_id : int ref = ref 0

(** Process registry: atom name → pid for named supervision children. *)
let process_registry : (string, int) Hashtbl.t = Hashtbl.create 8

(** Reverse map: pid → registered atom name (for re-registration on restart). *)
let pid_to_registry_name : (int, string) Hashtbl.t = Hashtbl.create 8

(** Explicit capability revocation table.
    Maps [(pid, epoch)] pairs that have been revoked via [revoke_cap].
    A cap is invalid if its (pid, epoch) is in this table OR if
    the actor's current epoch differs (implying a restart occurred). *)
let revocation_table : (int * int, unit) Hashtbl.t = Hashtbl.create 4

(* Numeric levels.  v1: 0=Debug 1=Info 2=Warn 3=Error.  v2 adds
   Trace=-1 below Debug and Fatal=4 above Error.  Default: Info. *)
let logger_level : int ref = ref 1

(* Mirrors March's `LogValue` ADT for runtime context storage. *)
type log_value =
  | LogStr of string
  | LogInt of int
  | LogFloat of float
  | LogBool of bool
  | LogAtom of string  (* atom name without leading colon *)
  | LogNull

(* Field stack: most-recent push at HEAD.  `with_scope` records depth
   on entry and truncates back to it on exit (via try_finally). *)
let logger_fields : (string * log_value) list ref = ref []

(* Appender registry: ordered list of (name, March callback).  When
   `logger_dispatch` fires a log entry, every registered appender's
   callback is invoked with the entry value.  Empty list ⇒ fall back
   to direct stderr write (preserves v1 behaviour for users who
   haven't configured appenders).

   The callback is a March function value of type `LogEntry -> Unit`.
   We invoke it via `apply_hook` (set after `apply` is defined). *)
let logger_appenders : (string * value) list ref = ref []

(* Per-module level overrides: `set_module_level("MyApp", Debug)` adds
   an entry; `level_for("MyApp")` consults this map first, then falls
   back to `logger_level`.  Module name "" is the default that applies
   when no override is registered. *)
let logger_module_levels : (string, int) Hashtbl.t = Hashtbl.create 8

(* Best-effort string representation of a LogValue for v1 shim consumers. *)
let log_value_to_string = function
  | LogStr s   -> s
  | LogInt n   -> string_of_int n
  | LogFloat f -> string_of_float f
  | LogBool b  -> if b then "true" else "false"
  | LogAtom a  -> ":" ^ a
  | LogNull    -> "null"

(* ---- Test output capture ---- *)

(* When Some buf, all print/log output is redirected here instead of stdout/stderr.
   Set by run_tests around each test body; None during normal execution. *)
let test_capture_buf : Buffer.t option ref = ref None

(* Flushed on every call, not just at exit: a long-running program (e.g. an
   HTTP server started via `forge run`, interpreted rather than compiled)
   writes print/println output through here on every request. Without an
   explicit flush, OCaml's stdout channel buffers silently until the process
   exits — logs redirected to a file or pipe (`forge run > server.log 2>&1`)
   never appear until the process is killed, even though the same program
   looks fine interactively (a terminal's own line-buffering can mask the
   channel-level buffering underneath). Mirrors capture_ewriteln below, which
   already flushes on every call for the same reason. *)
let capture_write (s : string) : unit =
  match !test_capture_buf with
  | Some buf -> Buffer.add_string buf s
  | None -> print_string s; flush stdout

let capture_writeln (s : string) : unit =
  match !test_capture_buf with
  | Some buf -> Buffer.add_string buf s; Buffer.add_char buf '\n'
  | None -> print_endline s; flush stdout

(* Logger output goes to stderr normally; redirect to capture buf during tests. *)
let capture_ewriteln (s : string) : unit =
  match !test_capture_buf with
  | Some buf -> Buffer.add_string buf s; Buffer.add_char buf '\n'
  | None -> Printf.eprintf "%s\n%!" s

(* ---- Actor.call reply tracking ---- *)

(* Pending synchronous call replies: call_ref -> reply value. *)
let pending_replies : (int, value) Hashtbl.t = Hashtbl.create 4

(** When each pending reply was stored, in Unix ms. [actor_call] compares this
    against the deadline it computed from its `timeout_ms` argument: the
    interpreter's scheduler runs a handler to completion inside one pass, so
    "did a reply land?" alone cannot tell a fast handler from one that took ten
    seconds — the reply is there either way. Timestamping the reply at the
    moment it is produced is what makes the deadline real.
    See specs/todos/2026-08-11-interpreter-actor-call-timeout-not-enforced.md. *)
let pending_reply_times : (int, float) Hashtbl.t = Hashtbl.create 4

let next_call_ref : int ref = ref 0

(** The interpreter's open-call table (the compiled runtime's is "Open calls"
    in runtime/march_runtime.c): call ref -> (pid of the actor holding the
    reply channel, tracked).  [actor_call] opens an entry; a reply closes it;
    [actor_abandon] and the death of the holder fail it, recording why in
    [call_failures].  Tracked is false once the ref
    was kept with [actor_reply_retain]: it may be anywhere, so the holder's
    death does not fail it. *)
let open_calls : (int, int * bool) Hashtbl.t = Hashtbl.create 4

(** Why a call got no answer: stdlib/actor.march's [CallFailure].
    [Call_abandoned None] is the runtime's own abandonment, [Some r] an
    [Actor.abandon(reply_to, r)]. *)
type call_error =
  | Call_timeout
  | Call_abandoned of string option
  | Call_actor_died
  | Call_not_alive
  | Call_not_found

(** The [CallFailure] value a typed [actor_call] returns in [Err]. *)
let call_error_value : call_error -> value = function
  | Call_timeout -> VCon ("CallTimeout", [])
  | Call_abandoned r -> VCon ("Abandoned", [VString (Option.value r ~default:"")])
  | Call_actor_died -> VCon ("ActorDied", [])
  | Call_not_alive -> VCon ("NotAlive", [])
  | Call_not_found -> VCon ("ActorNotFound", [])

(** The text [actor_call_untyped] returns in [Err]: [CallFailure.to_string]. *)
let call_error_text : call_error -> string = function
  | Call_timeout -> "no reply (timeout or unhandled Call)"
  | Call_abandoned None -> "abandoned"
  | Call_abandoned (Some r) -> "abandoned: " ^ r
  | Call_actor_died -> "actor died"
  | Call_not_alive -> "actor not alive"
  | Call_not_found -> "actor not found"

(** Failed calls: call ref -> why [actor_call] returns [Err]. *)
let call_failures : (int, call_error) Hashtbl.t = Hashtbl.create 4

(** Fail [ref_id]'s call with [reason], if it is still open. *)
let open_call_fail (ref_id : int) (reason : call_error) : unit =
  if Hashtbl.mem open_calls ref_id then begin
    Hashtbl.remove open_calls ref_id;
    Hashtbl.replace call_failures ref_id reason
  end

(** The actor [pid] died: fail every tracked call it holds. *)
let open_calls_actor_died (pid : int) : unit =
  if Hashtbl.length open_calls > 0 then begin
    let held = Hashtbl.fold (fun ref_id (holder, tracked) acc ->
        if holder = pid && tracked then ref_id :: acc else acc) open_calls [] in
    List.iter (fun ref_id -> open_call_fail ref_id Call_actor_died) held
  end

(** Pid of the actor whose handler is currently executing.
    Set by [run_scheduler] when entering a handler; used by [self] and [receive]. *)
let current_pid : int option ref = ref None

(* ------------------------------------------------------------------ *)
(* Ring buffer helpers                                                 *)
(* ------------------------------------------------------------------ *)

let ring_create cap =
  { rb_arr = Array.make cap None; rb_head = 0; rb_size = 0; rb_cap = cap }

let ring_push r x =
  r.rb_arr.(r.rb_head) <- Some x;
  r.rb_head <- (r.rb_head + 1) mod r.rb_cap;
  if r.rb_size < r.rb_cap then r.rb_size <- r.rb_size + 1

(** [ring_get r i] returns entry at logical index i (0 = most recent). *)
let ring_get r i =
  if i < 0 || i >= r.rb_size then None
  else
    let idx = ((r.rb_head - 1 - i) + r.rb_cap * 2) mod r.rb_cap in
    r.rb_arr.(idx)

(* Snapshot oldest-to-newest as a March List. ring_get uses 0 = newest, so
   iterating 0..n-1 with a prepend yields oldest first. *)
let ring_to_list r =
  let n = r.rb_size in
  let rec go i acc =
    if i >= n then acc
    else
      let v = match ring_get r i with Some x -> x | None -> assert false in
      go (i + 1) (VCon ("Cons", [v; acc]))
  in
  go 0 (VCon ("Nil", []))

(** [ring_pop_oldest r] removes and returns the oldest element (FIFO head).
    Clears the slot for GC. Returns None if empty. *)
let ring_pop_oldest r =
  if r.rb_size = 0 then None
  else begin
    let idx = ((r.rb_head - r.rb_size) + r.rb_cap * 2) mod r.rb_cap in
    let v = r.rb_arr.(idx) in
    r.rb_arr.(idx) <- None;
    r.rb_size <- r.rb_size - 1;
    v
  end

(* ------------------------------------------------------------------ *)
(* Debug trace types                                                   *)
(* ------------------------------------------------------------------ *)

exception Match_failure of string

(** Raised when an [assert] expression fails during test execution.
    Carries a human-readable failure message. *)
exception Assert_failure of string

(** Raised by [receive()] when the actor's mailbox is empty.
    The scheduler catches this and re-queues the triggering message at the
    front of the mailbox so the handler can retry when a sub-message arrives. *)
exception BlockedOnReceive

(* ------------------------------------------------------------------ *)
(* March call stack for backtraces                                     *)
(* ------------------------------------------------------------------ *)

(** Decode an internal vault key string back to a March value.
    Mirrors vault_key_of_value.  Complex keys (Tuple, Ctor) are returned
    as raw VString; simple scalar keys are fully reconstructed. *)
let vault_decode_key (k : string) : value =
  let n = String.length k in
  if n >= 2 && k.[1] = ':' then
    let rest2 = String.sub k 2 (n - 2) in
    (match k.[0] with
     | 'i' -> (try VInt (int_of_string rest2) with _ -> VString k)
     | 'f' -> (try VFloat (float_of_string rest2) with _ -> VString k)
     | 'b' -> VBool (rest2 = "true")
     | 'a' -> VAtom rest2
     | 'u' -> VUnit
     | 's' ->
       (* "s:<len>:<str>" — find the colon separating length from content *)
       (match String.index_opt rest2 ':' with
        | None -> VString k
        | Some i ->
          VString (String.sub rest2 (i + 1) (String.length rest2 - i - 1)))
     | _ -> VString k)  (* Tuple/Ctor: return as raw string *)
  else VString k

(** Canonical string key for a March value used in vault tables.
    Panics if called with a non-serialisable value (function, pid, …). *)
let rec vault_key_of_value (v : value) : string =
  match v with
  | VInt n    -> Printf.sprintf "i:%d" n
  | VFloat f  -> Printf.sprintf "f:%h" f
  | VString s -> Printf.sprintf "s:%d:%s" (String.length s) s
  | VBool b   -> if b then "b:true" else "b:false"
  | VAtom a   -> Printf.sprintf "a:%s" a
  | VUnit     -> "u:"
  | VTuple vs ->
    Printf.sprintf "t:(%s)" (String.concat "," (List.map vault_key_of_value vs))
  | VCon (tag, []) -> Printf.sprintf "c:%s" tag
  | VCon (tag, args) ->
    Printf.sprintf "c:%s(%s)" tag (String.concat "," (List.map vault_key_of_value args))
  | _ ->
    eval_error "Vault: key must be a plain value (Int/String/Bool/Atom/Tuple/Ctor), got %s"
      (match v with
       | VClosure _ | VBuiltin _ -> "a function"
       | VPid _         -> "a Pid"
       | VTask _        -> "a Task"
       | VCancelToken _ -> "a CancelToken"
       | VTimerRef _    -> "a TimerRef"
       | _              -> "an unsupported value")

(** Tables retired by [vault_close]: no longer registered and holding no
    data.  A handle that outlived the close (a task still running when its
    session ended) finds an empty, unregistered table, as the compiled
    runtime's does; here that is a fresh throwaway one, so a closed table
    costs one entry in this set rather than its sixteen shards. *)
let vault_closed : (int, unit) Hashtbl.t = Hashtbl.create 8

(** Resolve a vault handle; panics with a clear message on bad handles. *)
let vault_lookup (id : int) : vault_table =
  match Hashtbl.find_opt vault_registry id with
  | Some tbl -> tbl
  | None when Hashtbl.mem vault_closed id -> vault_make_table id ""
  | None     -> eval_error "Vault: invalid table handle %d" id

(** Return the shard responsible for the pre-computed key string [k].
    Uses the string's structural hash masked to a non-negative value. *)
let vault_shard_for (k : string) (shards : vault_shard array) : vault_shard =
  let h = Hashtbl.hash k land 0x7FFFFFFF in
  shards.(h mod vault_num_stripes)

(* ------------------------------------------------------------------ *)
(* Pattern matching                                                    *)
(* ------------------------------------------------------------------ *)

(** March [Int] is 63-bit. The interpreter stores it in an OCaml [int], which is
    63-bit natively but only 32-bit under js_of_ocaml (the browser REPL,
    js/march_browser.ml). There a result that leaves the host range would
    silently wrap to a value native March never produces, so on a narrow host
    the Int builtins check and raise [int_overflow] instead. On native builds
    [narrow_int] is [false] and every helper below is the plain operator. *)
let narrow_int = Sys.int_size < 63

let int_overflow op =
  eval_error
    "%s: this result does not fit the browser REPL's %d-bit Int; native March uses 63-bit Int"
    op Sys.int_size

(** `+ - *` and negation on Int panic when the result leaves the range
    (specs/lang/type-system.md, "Int width and overflow"), with the message
    the compiled ([march_int_overflow]) and JS backends raise.  On a native
    host the range is OCaml's own 63-bit [int], so the host overflow test is
    the March one; on a narrow host it reports the host limit instead. *)
let arith_overflow op verb =
  if narrow_int then int_overflow op
  else eval_error "attempt to %s with overflow" verb

let int_add a b =
  let r = a + b in
  if (a >= 0) = (b >= 0) && (r >= 0) <> (a >= 0)
  then arith_overflow "+" "add" else r

let int_sub a b =
  let r = a - b in
  if (a >= 0) <> (b >= 0) && (r >= 0) <> (a >= 0)
  then arith_overflow "-" "subtract" else r

let int_mul a b =
  let r = a * b in
  if a <> 0
     && (r / a <> b || (a = -1 && b = min_int) || (b = -1 && a = min_int))
  then arith_overflow "*" "multiply" else r

let int_neg a =
  if a = min_int then arith_overflow "negate" "negate" else ~- a

(** The explicit wrapping forms (int_wrapping_add/sub/mul): modulo 2^63 on a
    native host, which is OCaml's own [int] arithmetic.  A narrow host cannot
    represent the 63-bit result, so there they keep the host-limit check. *)
let int_wrapping_add a b = if narrow_int then int_add a b else a + b
let int_wrapping_sub a b = if narrow_int then int_sub a b else a - b
let int_wrapping_mul a b = if narrow_int then int_mul a b else a * b

(** [Float.to_int] for the Float -> Int builtins ([op] is the builtin's name),
    [f] already rounded to a whole number.  NaN, and a value outside the
    63-bit range [-2^62, 2^62), panic (specs/lang/type-system.md, "Converting
    a Float to an Int") instead of returning what the host's conversion
    happens to give; the messages are the C runtime's (march_float_int_checked)
    byte for byte.  On a narrow host an in-range value can still exceed the
    host's own Int, which raises [int_overflow op]. *)
let int_of_float_checked op f =
  if Float.is_nan f then eval_error "%s: cannot convert NaN to Int" op
  else if not (f >= -0x1p62 && f < 0x1p62) then
    eval_error "%s: value out of Int range" op
  else if narrow_int
       && (f >= Float.of_int max_int +. 1. || f < Float.of_int min_int)
  then int_overflow op else Float.to_int f

let arith_num iop fop name = VBuiltin (name, function
    | [VInt a;   VInt b]   -> VInt   (iop a b)
    | [VFloat a; VFloat b] -> VFloat (fop a b)
    (* [+] on Scope values is Scope.union (ocap phase 5): a [()] side adds
       nothing, otherwise the texts join with ", ". *)
    | [VCon ("ScopeText", [VString x]); VCon ("ScopeText", [VString y])] when name = "+" ->
      VCon ("ScopeText", [VString (if x = "()" then y else if y = "()" then x else x ^ ", " ^ y)])
    | _ -> eval_error "builtin %s: expected two numbers of the same type" name)

(** Bare constructor tags that two or more types declare (filled by
    [register_type_ctors]); such a tag's [ctor_type_tbl] and
    [ctor_qualified_type_tbl] entries are whichever type registered last, so
    neither is trusted for it: see [ambiguous_ctor_type]. *)
let ambiguous_ctor_tags : (string, unit) Hashtbl.t = Hashtbl.create 8

(** Every (bare type name, arity) that declares a constructor tag, filled by
    [register_type_ctors] ([Hashtbl.add]: one binding per declaring type). *)
let ctor_arity_tbl : (string, string * int) Hashtbl.t = Hashtbl.create 64

(** The builtin ADTs' constructors, pre-registered in [ctor_type_tbl] with no
    arity: a user type that reuses one of these tags cannot be told apart
    from the builtin by arity, so such a tag keeps the old lookup. *)
let builtin_ctor_tags = [ "Ok"; "Err"; "Some"; "None"; "Cons"; "Nil" ]

(** Which type an ambiguous tag's value belongs to.  Two types that share a
    constructor tag (`GlobalRegistry.Names` and `Authority.Arg`'s `Names`)
    used to resolve to whichever registered last, so `==` on one ran the
    other's derived `eq` and answered `false`
    (specs/progress/2026-12-14-stdlib-derive-eq-missing-field-impl-silent.md).
    The value's arity narrows it: [`One t] when exactly one declaring type has
    that arity, [`Many] when several do (no impl may be trusted), [`Unknown]
    for a builtin tag (keep the old lookup). *)
let ambiguous_ctor_type (tag : string) (arity : int) =
  if List.mem tag builtin_ctor_tags then `Unknown
  else
    match Hashtbl.find_all ctor_arity_tbl tag
          |> List.filter (fun (_, a) -> a = arity)
          |> List.map fst |> List.sort_uniq String.compare with
    | [ t ] -> `One t
    | [] -> `Unknown
    | _ -> `Many

(** Look up the type name for a runtime value.
    Used by interface dispatch in [==], [eq], [compare], [show], [hash]. *)
let type_name_of_value = function
  | VInt _    -> Some "Int"
  | VFloat _  -> Some "Float"
  | VString _ -> Some "String"
  | VBool _   -> Some "Bool"
  | VCon (tag, args) when Hashtbl.mem ambiguous_ctor_tags tag ->
    (match ambiguous_ctor_type tag (List.length args) with
     | `One t -> Some t
     | `Many | `Unknown -> Hashtbl.find_opt ctor_type_tbl tag)
  | VCon (tag, _) -> Hashtbl.find_opt ctor_type_tbl tag
  | VRecord fields ->
    (* Look up record type by its field names *)
    let field_names = List.map fst fields in
    let key = String.concat "," (List.sort String.compare field_names) in
    Hashtbl.find_opt record_type_tbl key
  | _         -> None

let ctor_qualified_type_tbl : (string, string) Hashtbl.t = Hashtbl.create 8

(** Like [type_name_of_value], but a colliding [VCon]'s type resolves to its
    declaring-module-qualified name (e.g. "NA.Thing") instead of the bare
    short name, so a general-interface method call routes through
    [iface_method_tbl] to the actual argument's impl rather than whichever
    same-short-name type's impl happened to register last. Non-colliding
    values (the common case) fall back to [type_name_of_value] unchanged. *)
let dispatch_type_name_of_value = function
  | VCon (tag, _) as v ->
    (match Hashtbl.find_opt ctor_qualified_type_tbl tag with
     | Some qualified -> Some qualified
     | None -> type_name_of_value v)
  | v -> type_name_of_value v

(** The [iface] impl for value [v] whose bare type name is [tname]: a
    colliding type's own (declaring-module-qualified) slot first, see
    [dispatch_type_name_of_value]; else the bare slot.  Without the qualified
    slot, two same-short-name types' derived Show/Eq/Ord/Hash impls shared one
    last-writer-wins key and a value of one ran the other's impl. *)
let find_impl_for iface (v : value) (tname : string) =
  match v with
  | VCon (tag, args) when Hashtbl.mem ambiguous_ctor_tags tag ->
    (* [tname] came from [type_name_of_value], which narrowed the tag by
       arity when it could.  When several declaring types share the arity,
       no impl is the value's for sure: none is run, and `==` falls back to
       structural equality instead of another type's `eq`. *)
    (match ambiguous_ctor_type tag (List.length args) with
     | `Many -> None
     | `One _ | `Unknown -> Hashtbl.find_opt impl_tbl (iface, tname))
  | VCon (tag, _) ->
    (match Hashtbl.find_opt ctor_qualified_type_tbl tag with
     | Some q ->
       (match Hashtbl.find_opt impl_tbl (iface, q) with
        | Some f -> Some f
        (* A colliding type's own Show/Eq/Ord/Hash impl always claims its
           qualified slot (Eval, impl registration).  So when that slot is
           empty and [q] is not the bare name, the bare slot holds ANOTHER
           same-short-name type's impl: `JsonStream.Event` (no Eq) used to
           run `SwimDriver.Event`'s derived eq and answer `false`.  No impl,
           so `==` compares structurally. *)
        | None when q <> tname -> None
        | None -> Hashtbl.find_opt impl_tbl (iface, tname))
     | None -> Hashtbl.find_opt impl_tbl (iface, tname))
  | _ -> Hashtbl.find_opt impl_tbl (iface, tname)

(** Lexicographic order of two tuples: the first component pair that
    differs decides, each compared as [compare] would (a total order on
    Float, the component type's own [Ord] impl for an ADT). The prelude's
    [impl Ord((a, b))] .. 5-tuples are the compiled side of the same rule.
    [None] when a component pair has no order here (no [Ord] impl). *)
let rec tuple_compare (xs : value list) (ys : value list) : int option =
  match xs, ys with
  | [], [] -> Some 0
  | x :: xs', y :: ys' ->
    (match ord_compare_value x y with
     | Some 0 -> tuple_compare xs' ys'
     | r -> r)
  | _ -> None

and ord_compare_value (a : value) (b : value) : int option =
  match a, b with
  | VInt x, VInt y -> Some (Int.compare x y)
  | VFloat x, VFloat y -> Some (Float.compare x y)
  | VString x, VString y -> Some (String.compare x y)
  | VBool x, VBool y -> Some (Bool.compare x y)
  | VTuple xs, VTuple ys -> tuple_compare xs ys
  | _ ->
    (match type_name_of_value a with
     | Some tname ->
       (match find_impl_for "Ord" a tname with
        | Some cmp_fn ->
          (match !iface_dispatch_hook cmp_fn [a; b] with
           | VInt n -> Some n
           | _ -> None)
        | None -> None)
     | None -> None)

(** Structural equality, except that a record's fields are matched by name:
    [record_put] and [record_from_list] leave them in insertion order. *)
let rec structural_eq (a : value) (b : value) : bool =
  match a, b with
  | VRecord xs, VRecord ys ->
    let by_name = List.sort (fun (m, _) (n, _) -> String.compare m n) in
    List.length xs = List.length ys
    && List.for_all2 (fun (m, x) (n, y) -> m = n && structural_eq x y)
         (by_name xs) (by_name ys)
  | _ -> a = b

(** `==` on two values: the value's [Eq] impl when it has one, structural
    equality otherwise; a 2- to 12-tuple componentwise, by the same rule (the
    prelude's [impl Eq((a, b))] .. 12-tuples are the compiled side).  A wider
    tuple has no prelude impl, so compiled and JS compare it structurally;
    it does here too, for parity (specs/progress/
    2026-12-18-eq-tuples-wider-than-five-compare-structurally.md). *)
let rec eq_value (a : value) (b : value) : bool =
  match a, b with
  | VTuple xs, VTuple ys
    when List.length xs >= 2 && List.length xs <= 12 ->
    List.length xs = List.length ys && List.for_all2 eq_value xs ys
  | _ ->
    let by_impl = match type_name_of_value a with
      | Some tname ->
        (match find_impl_for "Eq" a tname with
         | Some eq_fn -> Some (!iface_dispatch_hook eq_fn [a; b])
         | None -> None)
      | None -> None
    in
    (match by_impl with
     | Some (VBool r) -> r
     | _ -> structural_eq a b)

let cmp_op op_i op_f op_s op_b name = VBuiltin (name, function
    | [VInt a;    VInt b]    -> VBool (op_i a b)
    | [VFloat a;  VFloat b]  -> VBool (op_f a b)
    | [VString a; VString b] -> VBool (op_s a b)
    | [VBool a;   VBool b]   -> VBool (op_b a b)
    | [a; b] when (name = "==" || name = "!=") ->
      (* For == and !=, the Eq impl if available (componentwise for a tuple),
         else structural OCaml equality. *)
      let r = eq_value a b in
      VBool (if name = "!=" then not r else r)
    | [a; b] when (name = "<" || name = "<=" || name = ">" || name = ">=") ->
      (* For ordering operators, look up the Ord impl if available. *)
      let cmp_result = match a, b with
        | VTuple xs, VTuple ys ->
          Option.map (fun n -> VInt n) (tuple_compare xs ys)
        | _ ->
        match type_name_of_value a with
        | Some tname ->
          (match find_impl_for "Ord" a tname with
           | Some cmp_fn -> Some (!iface_dispatch_hook cmp_fn [a; b])
           | None        -> None)
        | None -> None
      in
      (match cmp_result with
       | Some (VInt n) ->
         VBool (match name with
                | "<"  -> n < 0
                | "<=" -> n <= 0
                | ">"  -> n > 0
                | ">=" -> n >= 0
                | _    -> false)
       | _ ->
         eval_error "builtin %s: no `Ord` implementation for this type" name)
    | [a; b] ->
      let type_of v = match v with
        | VInt _    -> "Int"    | VFloat _  -> "Float" | VString _ -> "String"
        | VBool _   -> "Bool"   | VAtom _   -> "Atom"  | VUnit     -> "Unit"
        | VTuple _  -> "Tuple"  | VRecord _ -> "Record"
        | VCon (t, _) -> t      | _         -> "value"
      in
      eval_error "builtin %s: cannot compare a %s with a %s — these types are not comparable"
        name (type_of a) (type_of b)
    | _ -> eval_error "builtin %s: expected two comparable values" name)

(** print/println use a display form (no quotes around strings). *)
let value_display v =
  match v with
  | VString s -> s
  | _         -> value_to_string v

let monitor_down_value = function
  | Normal -> VCon ("Normal", [])
  | Killed -> VCon ("Killed", [])
  | Crash msg -> VCon ("Crash", [VString msg])

let monitor_down_message mon_ref target_pid reason =
  VCon ("Down", [VInt mon_ref; VPid target_pid; monitor_down_value reason])

let fresh_monitor_id () =
  let id = !next_monitor_id in
  next_monitor_id := id + 1;
  id

(** Evaluate an actor's `init` expression with its `init(p1 : T1, …)`
    parameters (D24) bound to [args], in the actor's own module environment.
    The typechecker has already matched the arity for `spawn(A, …)` and for
    supervise-block child specs; the check here catches the dynamic
    `Supervisor.spec` path, which names the actor by string. *)
let eval_actor_init_state (env_ref : env ref) (def : actor_def) (actor_name : string)
    (args : value list) : value =
  let names = List.map (fun (p : param) -> p.param_name.txt) def.actor_init_params in
  if List.length names <> List.length args then
    eval_error "actor %s: its init takes %d argument%s, but %d %s supplied"
      actor_name (List.length names) (if List.length names = 1 then "" else "s")
      (List.length args) (if List.length args = 1 then "was" else "were");
  !eval_expr_hook (List.combine names args @ !env_ref) def.actor_init

(** Spawn a fresh child actor instance (for supervisor restarts).
    [crashed_pid] is the pid of the actor being replaced; its epoch is
    inherited and incremented so that old VCap values become stale.
    Returns the new pid. *)
let rec spawn_child_actor ?(crashed_pid : int option = None) ?(init_args : value list option = None)
    (child_actor_name : string) (supervisor_pid : int) : int =
  match Hashtbl.find_opt actor_defs_tbl child_actor_name with
  | None -> eval_error "restart: unknown child actor '%s'" child_actor_name
  | Some (child_def, child_env_ref) ->
    (* The replacement gets the crashed incarnation's `init` arguments (D24)
       unless the caller supplies its own (a first spawn from a child spec). *)
    let init_args = match init_args, crashed_pid with
      | Some args, _ -> args
      | None, Some old_pid ->
        (match Hashtbl.find_opt actor_registry old_pid with
         | Some old_inst -> old_inst.ai_init_args
         | None -> [])
      | None, None -> []
    in
    (* The replacement runs under the authority of the slot's first spawn,
       which each incarnation carries forward (design §7); a first spawn from
       a child spec, under the authority in force here. *)
    let authority = match crashed_pid with
      | Some old_pid ->
        (match Hashtbl.find_opt actor_registry old_pid with
         | Some old_inst -> old_inst.ai_authority
         | None -> !spawn_authority_hook child_def)
      | None -> !spawn_authority_hook child_def
    in
    let child_init_state =
      with_actor_authority authority (fun () ->
          eval_actor_init_state child_env_ref child_def child_actor_name init_args) in
    let child_pid = !next_pid in
    next_pid := child_pid + 1;
    (* Inherit epoch from crashed actor + 1 for proper stale-cap detection. *)
    let inherited_epoch = match crashed_pid with
      | None -> 0
      | Some old_pid ->
        (match Hashtbl.find_opt actor_registry old_pid with
         | Some old_inst -> old_inst.ai_epoch + 1
         | None -> 1)
    in
    let child_inst = {
      ai_name = child_actor_name; ai_def = child_def;
      ai_env_ref = child_env_ref; ai_authority = authority; ai_init_args = init_args;
      ai_state = child_init_state; ai_alive = true;
      ai_terminal_reason = Normal;
      ai_monitors = []; ai_mailbox = Queue.create ();
      ai_draining = false; ai_self_stop = None; ai_blocked = false;
      ai_supervisor = Some supervisor_pid;
      ai_restart_count = []; ai_epoch = inherited_epoch;
      ai_resources = [];
      ai_linear_values = [];
      ai_mbox_limit = 0; ai_mbox_policy = 0;
                 ai_slices = 0; ai_msgs_in = 0; ai_msgs_out = 0 } in
    Hashtbl.add actor_registry child_pid child_inst;
    (* Re-register in process registry if the crashed actor had a name *)
    (match crashed_pid with
     | None -> ()
     | Some old_pid ->
       (match Hashtbl.find_opt pid_to_registry_name old_pid with
        | None -> ()
        | Some name ->
          Hashtbl.remove pid_to_registry_name old_pid;
          Hashtbl.replace process_registry name child_pid;
          Hashtbl.replace pid_to_registry_name child_pid name));
    (* Carry the crashed incarnation's [named_registry] names forward onto
       the replacement (mirrors march_respawn_child's reg_names_pending
       consume). Each name is decided individually by the same "first live
       claim wins" rule [actor_register] enforces: if some OTHER live actor
       claimed that exact name during the restart window, the carried
       registration is DROPPED rather than stealing it back — that is the
       registry's normal contract, not an error, so it isn't reported. *)
    (match crashed_pid with
     | None -> ()
     | Some old_pid ->
       (match Hashtbl.find_opt reg_names_pending old_pid with
        | None -> ()
        | Some names ->
          Hashtbl.remove reg_names_pending old_pid;
          List.iter (fun name ->
            let held_by_live_other =
              match Hashtbl.find_opt named_registry name with
              | Some owner when owner <> child_pid ->
                (match Hashtbl.find_opt actor_registry owner with
                 | Some inst -> inst.ai_alive
                 | None      -> false)
              | _ -> false
            in
            if not held_by_live_other then
              Hashtbl.replace named_registry name child_pid) names));
    (* A child that is itself a supervisor starts its own children, on its
       first spawn and on every restart. *)
    start_supervised_children child_pid;
    child_pid

(** Start the children of the `supervise` block of the actor just registered
    as [sup_pid], and put their pids in its state. Does nothing for an actor
    without a `supervise` block.

    [spawn(A)] in eval.ml does this itself for the actor being spawned. This
    is for a supervisor that is a CHILD (of a `supervise` block or a
    `Supervisor.spec`): its spawn goes through code that only evaluates its
    `init`, so without this call a nested supervisor had no children at all
    and its child fields kept their `init` placeholders
    (test/cap_mock/cap_mock_supervised_nested.march printed nothing).

    The children are spawned under the supervisor's own authority, the one
    its slot's first spawn fixed, as the compiled spawn glue does. Recursive
    through [spawn_child_actor], so any depth of nesting works. *)
and start_supervised_children (sup_pid : int) : unit =
  match Hashtbl.find_opt actor_registry sup_pid with
  | None -> ()
  | Some sup_inst ->
    (match sup_inst.ai_def.actor_supervise with
     | None -> ()
     | Some sup_cfg ->
       let init_names =
         List.map (fun (p : param) -> p.param_name.txt) sup_inst.ai_def.actor_init_params in
       let init_env =
         (try List.combine init_names sup_inst.ai_init_args with Invalid_argument _ -> [])
         @ !(sup_inst.ai_env_ref) in
       let child_pids =
         with_actor_authority sup_inst.ai_authority (fun () ->
             List.map (fun sf ->
                 let child_actor_name = match sf.sf_ty with
                   | TyCon (n, []) -> n.txt
                   | _ -> eval_error "supervise: child type must be a simple actor name"
                 in
                 let child_args = List.map (!eval_expr_hook init_env) sf.sf_init_args in
                 (sf.sf_name.txt,
                  spawn_child_actor ~init_args:(Some child_args) child_actor_name sup_pid))
               sup_cfg.sc_fields) in
       (match sup_inst.ai_state with
        | VRecord fields ->
          let updated = List.map (fun (fname, fval) ->
              match List.assoc_opt fname child_pids with
              | Some cpid -> (fname, VInt cpid)
              | None -> (fname, fval)) fields in
          let extras = List.filter_map (fun (fname, cpid) ->
              if List.assoc_opt fname fields = None then Some (fname, VInt cpid) else None)
              child_pids in
          sup_inst.ai_state <- VRecord (updated @ extras)
        | _ -> ()))

(** Should a child with restart policy [rt] be brought back after dying for
    [reason]?  Mirrors [march_child_should_restart] in runtime/march_runtime.c
    exactly — both backends must agree on identical source.

      policy      Crash   Killed   Normal
      permanent   yes     yes      no
      transient   yes     no       no
      temporary   no      no       no

    March's [Permanent] is deliberately not OTP's: it does not restart on a
    normal exit. See specs/2026-09-08-supervise-child-spec-design.md §4. *)
let child_should_restart (rt : restart_type) (reason : monitor_down_reason) : bool =
  match reason with
  | Normal -> false
  | _ ->
    (match rt with
     | Permanent -> true
     | Transient -> (match reason with Crash _ -> true | _ -> false)
     | Temporary -> false)

(** The declared restart policy of whichever supervise-block child currently
    holds [crashed_pid] in [sup_inst]'s state, or [Permanent] if the child
    cannot be identified — the conservative direction, matching the runtime's
    unset-terminal_reason fallback: an unknown child restarts as it did before
    restart types existed, rather than being silently retired. *)
let child_restart_policy (sup_inst : actor_inst) (crashed_pid : int) : restart_type =
  match sup_inst.ai_def.actor_supervise with
  | None -> Permanent
  | Some sup_cfg ->
    let fname = match sup_inst.ai_state with
      | VRecord fields ->
        (match List.find_opt (fun (_, v) -> v = VInt crashed_pid) fields with
         | Some (k, _) -> Some k | None -> None)
      | _ -> None
    in
    (match fname with
     | None -> Permanent
     | Some fname ->
       (match List.find_opt (fun sf -> sf.sf_name.txt = fname) sup_cfg.sc_fields with
        | Some sf -> sf.sf_restart
        | None -> Permanent))

(** Restart a supervisor's crashed child under one_for_one strategy.
    Finds which field in the supervisor state held the crashed pid,
    spawns a new child, and updates the supervisor's state. *)
let rec one_for_one_restart (sup_pid : int) (crashed_pid : int) : unit =
  match Hashtbl.find_opt actor_registry sup_pid with
  | None -> crash_actor sup_pid "supervisor lost"
  | Some sup_inst ->
    (match sup_inst.ai_def.actor_supervise with
     | None -> ()
     | Some sup_cfg ->
       (* Find which child field had crashed_pid *)
       let crashed_field = match sup_inst.ai_state with
         | VRecord fields ->
           List.find_opt (fun (_, v) -> v = VInt crashed_pid) fields
           |> Option.map fst
         | _ -> None
       in
       (match crashed_field with
        | None -> ()
        | Some fname ->
          (* Find the actor type for this field *)
          let child_type_opt = List.find_opt (fun sf -> sf.sf_name.txt = fname)
                                 sup_cfg.sc_fields in
          (match child_type_opt with
           | None -> ()
           | Some sf ->
             let child_actor_name = match sf.sf_ty with
               | TyCon (n, []) -> n.txt
               | _ -> ""
             in
             if child_actor_name <> "" then begin
               (* Check max_restarts window *)
               let now = Unix.gettimeofday () in
               let window = float_of_int sup_cfg.sc_window_secs in
               let recent = List.filter (fun (ts, _) -> now -. ts < window)
                              sup_inst.ai_restart_count in
               let restart_count = List.fold_left (fun acc (_, n) -> acc + n) 0 recent in
               if restart_count >= sup_cfg.sc_max_restarts then begin
                 (* Exceeded max_restarts — crash the supervisor *)
                 crash_actor sup_pid "max_restarts exceeded"
               end else begin
                 (* Update restart history *)
                 sup_inst.ai_restart_count <- recent @ [(now, 1)];
                 (* Spawn a new child, inheriting epoch from crashed actor *)
                 let new_pid = spawn_child_actor ~crashed_pid:(Some crashed_pid) child_actor_name sup_pid in
                 (* Update the supervisor's state record *)
                 (match sup_inst.ai_state with
                  | VRecord fields ->
                    sup_inst.ai_state <- VRecord (List.map (fun (k, v) ->
                      if k = fname then (k, VInt new_pid) else (k, v)) fields)
                  | _ -> ())
               end
             end)))

(** Restart under one_for_all: kill all siblings, then respawn all children. *)
and one_for_all_restart (sup_pid : int) (_crashed_pid : int) : unit =
  match Hashtbl.find_opt actor_registry sup_pid with
  | None -> ()
  | Some sup_inst ->
    (match sup_inst.ai_def.actor_supervise with
     | None -> ()
     | Some sup_cfg ->
       let now = Unix.gettimeofday () in
       let window = float_of_int sup_cfg.sc_window_secs in
       let recent = List.filter (fun (ts, _) -> now -. ts < window)
                      sup_inst.ai_restart_count in
       let restart_count = List.fold_left (fun acc (_, n) -> acc + n) 0 recent in
       if restart_count >= sup_cfg.sc_max_restarts then begin
         crash_actor sup_pid "max_restarts exceeded"
       end else begin
         sup_inst.ai_restart_count <- recent @ [(now, 1)];
         (* Kill all children that are still alive *)
         let all_child_pids = match sup_inst.ai_state with
           | VRecord fields ->
             List.filter_map (fun (_, v) -> match v with VInt p -> Some p | _ -> None) fields
           | _ -> []
         in
         List.iter (fun cpid ->
           match Hashtbl.find_opt actor_registry cpid with
           | Some ci when ci.ai_alive ->
             (* Capture BEFORE the detach below: clearing [ai_supervisor]
                makes crash_actor's own capture gate false, and this sibling
                is unconditionally respawned a few lines down. *)
             capture_reg_names_pending cpid;
             ci.ai_supervisor <- None;  (* detach before crashing to prevent re-entry *)
             crash_actor cpid "one_for_all restart"
           | _ -> ()
         ) all_child_pids;
         (* Respawn all children in order, inheriting epoch from old pids *)
         let new_state = match sup_inst.ai_state with
           | VRecord fields ->
             let new_fields = List.map (fun (fname, old_val) ->
               match List.find_opt (fun sf -> sf.sf_name.txt = fname) sup_cfg.sc_fields with
               | None -> (fname, VInt 0)
               | Some sf when sf.sf_restart = Temporary ->
                 (* Swept up by the batch and killed like any other sibling,
                    but NOT brought back: the kill is internal machinery, this
                    respawn is the restart decision. The slot keeps the dead
                    child's pid, exactly as the runtime leaves the supervisor's
                    stored pid_index untouched when it skips a temporary child.
                    No single-child test sees this — a temporary child only
                    resurrects when a SIBLING crashes. *)
                 (fname, old_val)
               | Some sf ->
                 let child_actor_name = match sf.sf_ty with
                   | TyCon (n, []) -> n.txt | _ -> "" in
                 if child_actor_name = "" then (fname, VInt 0)
                 else
                   let old_pid = match old_val with VInt p -> Some p | _ -> None in
                   (fname, VInt (spawn_child_actor ~crashed_pid:old_pid child_actor_name sup_pid))
             ) fields in
             VRecord new_fields
           | other -> other
         in
         sup_inst.ai_state <- new_state
       end)

(** Restart under rest_for_one: kill children ordered after the crashed one,
    then respawn only those. *)
and rest_for_one_restart (sup_pid : int) (crashed_pid : int) : unit =
  match Hashtbl.find_opt actor_registry sup_pid with
  | None -> ()
  | Some sup_inst ->
    (match sup_inst.ai_def.actor_supervise with
     | None -> ()
     | Some sup_cfg ->
       let now = Unix.gettimeofday () in
       let window = float_of_int sup_cfg.sc_window_secs in
       let recent = List.filter (fun (ts, _) -> now -. ts < window)
                      sup_inst.ai_restart_count in
       let restart_count = List.fold_left (fun acc (_, n) -> acc + n) 0 recent in
       if restart_count >= sup_cfg.sc_max_restarts then begin
         crash_actor sup_pid "max_restarts exceeded"
       end else begin
         sup_inst.ai_restart_count <- recent @ [(now, 1)];
         (* Find the index of the crashed child in declaration order *)
         let order = List.map (fun n -> n.txt) sup_cfg.sc_order in
         let crashed_fname = match sup_inst.ai_state with
           | VRecord fields ->
             (match List.find_opt (fun (_, v) -> v = VInt crashed_pid) fields with
              | Some (k, _) -> k | None -> "")
           | _ -> ""
         in
         let crashed_idx =
           let rec find_idx i = function
             | [] -> -1
             | x :: _ when x = crashed_fname -> i
             | _ :: rest -> find_idx (i + 1) rest
           in find_idx 0 order
         in
         if crashed_idx >= 0 then begin
           (* Kill siblings that come after the crashed child *)
           let rest_names = List.filteri (fun i _ -> i > crashed_idx) order in
           List.iter (fun fname ->
             let cpid = match sup_inst.ai_state with
               | VRecord fields ->
                 (match List.assoc_opt fname fields with Some (VInt p) -> p | _ -> -1)
               | _ -> -1
             in
             if cpid >= 0 then
               (match Hashtbl.find_opt actor_registry cpid with
                | Some ci when ci.ai_alive ->
                  (* Same reason as one_for_all_restart's identical call:
                     capture before the detach, or this sibling's names are
                     lost even though it is respawned below. *)
                  capture_reg_names_pending cpid;
                  ci.ai_supervisor <- None;
                  crash_actor cpid "rest_for_one restart"
                | _ -> ())
           ) rest_names;
           (* Respawn crashed child + rest in order, inheriting epoch from old pids *)
           let to_respawn = List.filteri (fun i _ -> i >= crashed_idx) order in
           let new_state = match sup_inst.ai_state with
             | VRecord fields ->
               let updated = List.fold_left (fun acc fname ->
                 match List.find_opt (fun sf -> sf.sf_name.txt = fname) sup_cfg.sc_fields with
                 | None -> acc
                 | Some sf when sf.sf_restart = Temporary ->
                   (* See one_for_all_restart's identical skip: killed by the
                      sweep, never respawned. *)
                   acc
                 | Some sf ->
                   let child_actor_name = match sf.sf_ty with
                     | TyCon (n, []) -> n.txt | _ -> "" in
                   if child_actor_name = "" then acc
                   else
                     let old_pid = match List.assoc_opt fname acc with
                       | Some (VInt p) -> Some p | _ -> None in
                     let new_pid = spawn_child_actor ~crashed_pid:old_pid child_actor_name sup_pid in
                     List.map (fun (k, v) ->
                       if k = fname then (k, VInt new_pid) else (k, v)) acc
               ) fields to_respawn in
               VRecord updated
             | other -> other
           in
           sup_inst.ai_state <- new_state
         end
       end)

(** Notify a dynamic supervisor that one of its children crashed. *)
and notify_dyn_supervisor (sup_name : string) (crashed_pid : int)
    (reason : monitor_down_reason) : unit =
  match Hashtbl.find_opt dyn_sup_registry sup_name with
  | None -> ()
  | Some ds ->
    (match List.find_opt (fun e -> e.dce_pid = crashed_pid) ds.ds_children with
     | None -> ()
     | Some entry ->
       (* Remove from the list regardless of restart policy *)
       ds.ds_children <- List.filter (fun e -> e.dce_pid <> crashed_pid) ds.ds_children;
       let policy = match entry.dce_restart with
         | "transient" -> Transient
         | "temporary" -> Temporary
         | _           -> Permanent
       in
       if not (child_should_restart policy reason) then ()
       else begin
         (* Permanent or transient: attempt restart within budget *)
         let now = Unix.gettimeofday () in
         let window = float_of_int ds.ds_window_secs in
         let recent = List.filter (fun (ts, _) -> now -. ts < window)
                        ds.ds_restart_count in
         let restart_count = List.fold_left (fun acc (_, n) -> acc + n) 0 recent in
         if restart_count < ds.ds_max_restarts then begin
           ds.ds_restart_count <- recent @ [(now, 1)];
           let new_pid = spawn_child_actor ~crashed_pid:(Some crashed_pid)
                           entry.dce_actor_name ds.ds_vpid in
           ds.ds_children <- { entry with dce_pid = new_pid } :: ds.ds_children
         end
       end)

(** Notify a supervisor that a child has crashed, triggering the appropriate
    restart strategy. *)
and notify_supervisor (sup_pid : int) (crashed_pid : int)
    (reason : monitor_down_reason) : unit =
  match Hashtbl.find_opt actor_registry sup_pid with
  | None ->
    (* Check if this is a dynamic supervisor virtual pid *)
    (match Hashtbl.find_opt dyn_sup_vpid_map sup_pid with
     | Some sup_name -> notify_dyn_supervisor sup_name crashed_pid reason
     | None -> ())
  | Some sup_inst ->
    (match sup_inst.ai_def.actor_supervise with
     | None -> ()
     | Some sup_cfg ->
       (* Per-child restart policy, filtered BEFORE the strategy runs so a
          death that will not restart also charges nothing against
          ai_restart_count (each strategy debits the budget on entry). Same
          placement, and the same reason, as the runtime's filter sitting
          ahead of its crash_streak update. *)
       if not (child_should_restart (child_restart_policy sup_inst crashed_pid) reason)
       then ()
       else
       (match sup_cfg.sc_strategy with
        | OneForOne  -> one_for_one_restart sup_pid crashed_pid
        | OneForAll  -> one_for_all_restart sup_pid crashed_pid
        | RestForOne -> rest_for_one_restart sup_pid crashed_pid))

(** Crash an actor: mark dead, deliver Down to monitors,
    and notify any supervising actor for restart. *)
and crash_actor_with_reason (pid : int) (_reason : string)
    (down_reason : monitor_down_reason) : unit =
  match Hashtbl.find_opt actor_registry pid with
  | None -> ()
  | Some inst when not inst.ai_alive -> ()
  | Some inst ->
    let supervisor = inst.ai_supervisor in
    inst.ai_terminal_reason <- down_reason;
    inst.ai_alive <- false;
    (* Its callers learn now: every call it held fails with "actor died". *)
    open_calls_actor_died pid;
    (* Phase 6a: run resource cleanup in reverse acquisition order. *)
    List.iter (fun (_, cleanup) ->
      try cleanup ()
      with exn ->
        Printf.eprintf "warn: resource cleanup failed for actor %d: %s\n"
          pid (Printexc.to_string exn)
    ) (List.rev inst.ai_resources);
    inst.ai_resources <- [];  (* clear so cleanup doesn't re-run on double-crash *)
    (* Phase 6b: call Drop impl on each owned linear value, in reverse acquisition order.
       drop_fn is a March callable (VClosure or VBuiltin): value -> value.
       Errors are caught and logged so one failing drop cannot block others. *)
    List.iter (fun (v, drop_fn) ->
      try
        let _ = !apply_hook drop_fn [v] in ()
      with exn ->
        Printf.eprintf "warn: Drop handler failed for actor %d: %s\n"
          pid (Printexc.to_string exn)
    ) (List.rev inst.ai_linear_values);
    inst.ai_linear_values <- [];  (* clear to prevent re-run on double-crash *)
    (* Task 5: retire this actor's registered names from [named_registry]
       BEFORE any Down notification is delivered below (mirrors the
       runtime's do_actor_death -> registry_retire_actor placement, and the
       same reasoning: a watcher woken by a Down that immediately calls
       Actor.whereis/Actor.registered must not see the name still mapped to
       this dead pid). Compare-and-drop by pid, not by name alone, so a name
       already reassigned to a different live pid (stale-overwrite) is left
       untouched.

       Task 6 parity: snapshot the names FIRST if this actor is supervised,
       so a restart can re-establish them on the replacement. Unsupervised
       actors' names are simply dropped, as before. Siblings killed by
       one_for_all / rest_for_one have already had their [ai_supervisor]
       cleared by the time they get here, which is why those two strategies
       call [capture_reg_names_pending] themselves before clearing it. *)
    if supervisor <> None then capture_reg_names_pending pid;
    let dead_names =
      Hashtbl.fold
        (fun name owner acc -> if owner = pid then name :: acc else acc)
        named_registry []
    in
    List.iter (Hashtbl.remove named_registry) dead_names;
    (* Deliver Down(mon_ref, reason) to each watcher's mailbox *)
    List.iter (fun (mon_ref, watcher_pid) ->
      match Hashtbl.find_opt actor_registry watcher_pid with
      | Some watcher when watcher.ai_alive ->
        Queue.push (monitor_down_message mon_ref pid down_reason) watcher.ai_mailbox
      | _ -> ()
    ) inst.ai_monitors;
    (* Phase 2: notify supervisor for restart *)
    (match supervisor with
     | Some sup_pid -> notify_supervisor sup_pid pid down_reason
     | None -> ())

and crash_actor (pid : int) (reason : string) : unit =
  crash_actor_with_reason pid reason (Crash reason)

(** Graceful stop: drain [pid]'s mailbox, then end it with a NORMAL death.

    Mirrors the compiled runtime's march_actor_stop
    (specs/todos/2026-08-12-graceful-shutdown-and-drain.md):

    - the actor is marked draining first, so [mailbox_accepts] refuses new
      work while the queue is being worked off;
    - its queued messages are then run to completion, or until [deadline]
      (absolute Unix ms; [None] waits indefinitely) passes;
    - it dies NORMAL, which no restart type restarts, so stopping a child does
      not fight its supervisor.

    A supervisor stops its children FIRST and in REVERSE declaration order —
    the mirror of start order, the same order rest_for_one relies on — each
    with its own `shutdown` budget from the child spec. Each child is detached
    from the supervisor before it is stopped: an orderly teardown must not run
    a restart strategy against a parent that is itself on the way out.

    The drain runs on the interpreter's own eager scheduler, so unlike the
    compiled runtime there is no other thread to wait for: [drain_hook] is
    [run_scheduler], installed by eval.ml (this module is below it). *)
and drain_hook : (unit -> unit) ref = ref (fun () -> ())

and stop_actor (pid : int) (timeout_ms : int) : bool =
  match Hashtbl.find_opt actor_registry pid with
  | None -> false
  | Some inst when not inst.ai_alive || inst.ai_draining -> false
  | Some inst ->
    inst.ai_draining <- true;
    (* Children first, deepest-declared first. *)
    (match inst.ai_def.actor_supervise with
     | None -> ()
     | Some sup_cfg ->
       let names = List.map (fun n -> n.txt) sup_cfg.sc_order in
       let order = List.rev (List.mapi (fun i n -> (i, n)) names) in
       List.iter (fun (child_idx, fname) ->
           let child_pid = match inst.ai_state with
             | VRecord fields ->
               (match List.assoc_opt fname fields with Some (VInt p) -> p | _ -> -1)
             | _ -> -1
           in
           if child_pid >= 0 then
             match Hashtbl.find_opt actor_registry child_pid with
             | Some ci when ci.ai_alive ->
               ci.ai_supervisor <- None;
               let budget =
                 match List.find_opt (fun sf -> sf.sf_name.txt = fname)
                         sup_cfg.sc_fields with
                 | Some sf -> March_ast.Ast.shutdown_ms sf.sf_shutdown
                 | None    -> March_ast.Ast.shutdown_ms March_ast.Ast.default_shutdown
               in
               (* Same line, same order, as the compiled runtime's trace in
                  march_actor_stop: teardown order has no other observable
                  channel until actors get a terminate callback. *)
               if Sys.getenv_opt "MARCH_SUP_TRACE" <> None then
                 Printf.eprintf
                   "march: stopping supervised child %d (shutdown_ms=%d)\n%!"
                   child_idx budget;
               if budget = 0 then
                 crash_actor_with_reason child_pid "shutdown" Killed
               else
                 ignore (stop_actor child_pid budget)
             | _ -> ()
         ) order);
    (* Then this actor's own queue. Each pass of the scheduler drains every
       live actor's mailbox, so one pass is normally enough; the loop exists
       for handlers that enqueue further work onto this actor. *)
    let deadline =
      if timeout_ms < 0 then None
      else Some (Unix.gettimeofday () *. 1000. +. float_of_int timeout_ms)
    in
    let past_deadline () =
      match deadline with
      | None -> false
      | Some d -> Unix.gettimeofday () *. 1000. >= d
    in
    let rec drain () =
      if not (Queue.is_empty inst.ai_mailbox) && not (past_deadline ()) then begin
        let before = Queue.length inst.ai_mailbox in
        !drain_hook ();
        if Queue.length inst.ai_mailbox < before then drain ()
      end
    in
    if !current_pid = Some pid then begin
      (* Stopping ITSELF, from inside one of its own handlers: that handler
         has not returned yet, so neither the rest of the queue nor on_stop
         (which must see the state the handler returns) can run here. The
         scheduler finishes it — see [finish_self_stop]. *)
      inst.ai_self_stop <- Some deadline;
      true
    end else begin
      if timeout_ms <> 0 then drain ();
      (* A handler still blocked in `receive()` is abandoned by the stop, as
         the compiled runtime's stop trap abandons it, and on_stop does not
         run: the state that handler would have returned does not exist
         (specs/lang/actors.md, "on_stop";
         specs/progress/2026-11-24-on-stop-after-stop-in-nested-receive-diverges.md). *)
      if not (past_deadline ()) && not inst.ai_blocked then run_on_stop pid inst deadline;
      crash_actor_with_reason pid "stopped" Normal;
      true
    end

(** Run [inst]'s `on_stop` callback, if it has one: the last step of a graceful
    stop, after the drain and before the NORMAL death.

    Semantics (specs/lang/actors.md, decided 2026-09-22 on OTP's terminate/2):
    it may send; a failure inside it is logged and the death proceeds as if it
    had returned; it never runs on kill; and it is bounded by the stop
    deadline. The interpreter cannot preempt a running callback, so the
    deadline binds only where the callback BLOCKS: a `receive()` it cannot
    satisfy (a draining actor accepts no new messages) waits out the deadline
    and the actor is then killed, as the compiled runtime kills it. *)
and run_on_stop (pid : int) (inst : actor_inst) (deadline : float option) : unit =
  match inst.ai_def.actor_on_stop with
  | None -> ()
  | Some h ->
    let prev_pid = !current_pid in
    current_pid := Some pid;
    let env = [("state", inst.ai_state); ("self", VPid pid)] @ !(inst.ai_env_ref) in
    (match with_actor_authority inst.ai_authority (fun () -> !eval_expr_hook env h.ah_body) with
     | _ -> ()
     | exception BlockedOnReceive ->
       (match deadline with
        | Some d ->
          let wait = d -. Unix.gettimeofday () *. 1000. in
          if wait > 0. then Unix.sleepf (wait /. 1000.)
        | None -> ());
       current_pid := prev_pid;
       crash_actor_with_reason pid "shutdown" Killed
     | exception exn ->
       Printf.eprintf "march: actor on_stop callback failed (the actor still stops): %s\n%!"
         (match exn with
          | Eval_error m -> m
          | e -> Printexc.to_string e));
    current_pid := prev_pid

(** The second half of a self-stop ([ai_self_stop]), called by the scheduler
    after each of [pid]'s handlers returns: once the queue is empty (or the
    deadline has passed) run on_stop and die NORMAL. *)
and finish_self_stop (pid : int) : unit =
  match Hashtbl.find_opt actor_registry pid with
  | Some ({ ai_alive = true; ai_self_stop = Some deadline; _ } as inst) ->
    let past =
      match deadline with
      | None -> false
      | Some d -> Unix.gettimeofday () *. 1000. >= d
    in
    if Queue.is_empty inst.ai_mailbox || past then begin
      inst.ai_self_stop <- None;
      if not past then run_on_stop pid inst deadline;
      crash_actor_with_reason pid "stopped" Normal
    end
  | _ -> ()

(** Task 9: interpreter-side counter for messages dropped by bounded-mailbox
    overflow policies. Mirrors the compiled runtime's
    MARCH_STAT_MSGS_DROPPED (march_sched_stat(4)), surfaced to March via
    sched_stat(4) / Scheduler.dropped_messages(). *)
let dropped_messages_count = ref 0

(** Will [inst] accept a new message? False once it is draining — that is what
    makes actor_stop a shutdown rather than a pause, and it mirrors
    march_send's MARCH_SEND_DRAINING rejection in the compiled runtime. *)
let mailbox_accepts (inst : actor_inst) : bool =
  inst.ai_alive && not inst.ai_draining

(** Task 9: enqueue [msg] onto [inst]'s mailbox, honoring its bounded-mailbox
    policy (set via actor_set_mailbox_limit / Actor.set_queue_limit).
    - limit <= 0 (default): unbounded, always enqueue.
    - policy 3 (block): the interpreter's single-threaded eager scheduler
      cannot park a sender without deadlocking, so block is treated as
      unbounded here (documented divergence — see stdlib/actor.march).
    - policy 1 (drop_new): reject the incoming message when at capacity.
    - policy 2 (drop_old): evict the oldest queued message to make room.
    - unrecognized policy: falls back to unbounded (defensive default). *)

let mailbox_enqueue_raw (inst : actor_inst) (msg : value) : unit =
  let limit = inst.ai_mbox_limit in
  if limit <= 0 then
    Queue.push msg inst.ai_mailbox
  else
    match inst.ai_mbox_policy with
    | 3 -> Queue.push msg inst.ai_mailbox
      (* block_sender: unreachable since 2026-09-14 -- actor_set_mailbox_limit
         refuses policy 3 under the interpreter (eval_builtins.ml). Kept as the
         safe fallback should a policy arrive another way. *)
    | 1 ->
      if Queue.length inst.ai_mailbox < limit then
        Queue.push msg inst.ai_mailbox
      else
        incr dropped_messages_count (* drop_new: reject the incoming message *)
    | 2 ->
      if Queue.length inst.ai_mailbox >= limit && not (Queue.is_empty inst.ai_mailbox) then begin
        ignore (Queue.pop inst.ai_mailbox);
        incr dropped_messages_count
      end;
      Queue.push msg inst.ai_mailbox (* drop_old: evict oldest, then enqueue *)
    | _ -> Queue.push msg inst.ai_mailbox

let count_send () =
  match !current_pid with
  | Some p -> (match Hashtbl.find_opt actor_registry p with
               | Some sender -> sender.ai_msgs_out <- sender.ai_msgs_out + 1
               | None -> ())
  | None -> ()

(** A reply channel sent on in a message moves to the actor it is sent to: the
    holder of each open call whose channel is an argument the receiving
    handler declares [Reply(T)] becomes [inst], so [inst]'s death fails the
    call and the sender's no longer does.  A call's own channel (its first
    argument) already names [inst]. *)
let move_reply_holders (inst : actor_inst) (msg : value) : unit =
  if Hashtbl.length open_calls > 0 then
    match msg with
    | VCon (tag, args) ->
      let bare = match String.rindex_opt tag '.' with
        | Some i -> String.sub tag (i + 1) (String.length tag - i - 1)
        | None -> tag in
      (match List.find_opt (fun (h : actor_handler) -> h.ah_msg.txt = bare)
               inst.ai_def.actor_handlers with
       | None -> ()
       | Some h ->
         let is_reply (p : param) = match p.param_ty with
           | Some (TyCon ({ txt = ("Reply" | "Actor.Reply"); _ }, [_])) -> true
           | _ -> false in
         let pid = Hashtbl.fold (fun pid i acc -> if i == inst then Some pid else acc)
             actor_registry None in
         (match pid with
          | None -> ()
          | Some pid ->
            List.iteri (fun i (p : param) ->
                match List.nth_opt args i with
                | Some (VInt id) when is_reply p ->
                  (match Hashtbl.find_opt open_calls id with
                   | Some (_, tracked) -> Hashtbl.replace open_calls id (pid, tracked)
                   | None -> ())
                | _ -> ()) h.ah_params))
    | _ -> ()

let mailbox_enqueue (inst : actor_inst) (msg : value) : unit =
  if inst.ai_draining then () else
  move_reply_holders inst msg;
  let before = Queue.length inst.ai_mailbox in
  mailbox_enqueue_raw inst msg;
  (* Enqueued (not dropped): count it on the sender (observe msgs_out).
     A drop_old enqueue keeps the length but still enqueued this one. *)
  if Queue.length inst.ai_mailbox > before
     || (inst.ai_mbox_policy = 2 && inst.ai_mbox_limit > 0) then count_send ()



(** Register a monitor: watcher_pid observes target_pid. Returns monitor_ref. *)
let monitor_actor ~watcher_pid ~target_pid : int =
  let mon_ref = fresh_monitor_id () in
  (match Hashtbl.find_opt actor_registry target_pid with
   | Some inst when inst.ai_alive ->
     inst.ai_monitors <- (mon_ref, watcher_pid) :: inst.ai_monitors
   | target ->
     (* Target already dead — immediately deliver Down to watcher *)
     let reason = match target with
       | Some inst -> inst.ai_terminal_reason
       | None -> Normal
     in
     (match Hashtbl.find_opt actor_registry watcher_pid with
      | Some watcher when watcher.ai_alive ->
        Queue.push (monitor_down_message mon_ref target_pid reason) watcher.ai_mailbox
      | _ -> ()));
  mon_ref

(** Remove a monitor by its ref. Scans all actors. *)
let demonitor_actor (mon_ref : int) : unit =
  Hashtbl.iter (fun _ (inst : actor_inst) ->
    inst.ai_monitors <- List.filter (fun (m, _) -> m <> mon_ref) inst.ai_monitors
  ) actor_registry

(** Register an OS resource with an actor.
    [cleanup] is called in reverse acquisition order when the actor crashes.
    Safe to call on a dead or unknown actor (no-op). *)
let register_resource_ocaml (pid : int) (name : string) (cleanup : unit -> unit) : unit =
  match Hashtbl.find_opt actor_registry pid with
  | None -> ()
  | Some inst ->
    inst.ai_resources <- inst.ai_resources @ [(name, cleanup)]

(** [type_tag_of v] returns the type name string for value [v], used to look up
    Drop implementations in [impl_tbl].
    - Primitives map to their canonical type name.
    - Constructor values map to their constructor tag (works for single-constructor
      newtypes like [type FileHandle = FileHandle(Int)]).
    - Returns [None] for values without a registered impl (VPid, VClosure, etc.). *)
let type_tag_of (v : value) : string option =
  match v with
  | VInt _    -> Some "Int"
  | VFloat _  -> Some "Float"
  | VString _ -> Some "String"
  | VBool _   -> Some "Bool"
  | VUnit     -> Some "Unit"
  | VCon (tag, _) -> Some tag
  | _ -> None

(* ------------------------------------------------------------------ *)
(* Show dispatch helper                                                *)
(* ------------------------------------------------------------------ *)

(** Call the Show impl for [v] if one is registered, else fall back to
    value_to_string.  Used by to_string and println builtins so they
    respect user-defined impl Show even when the prelude is not loaded. *)
(* ── Portable hash primitives ─────────────────────────────────────────────
   Bit-for-bit reimplementations of the compiled runtime's hash functions
   (march_hash_int / march_hash_string, runtime/march_runtime.c) so the
   polymorphic `hash()` builtin agrees across backends. Both mask to 62 bits
   (non-negative, <= 2^62-1 = OCaml max_int) so the result fits the
   interpreter's 63-bit native-int Value exactly. See runtime/march_runtime.c
   MARCH_HASH_MASK for the invariant. *)
let march_hash_mask = 0x3FFFFFFFFFFFFFFFL

(* splitmix64 finalizer, matching march_hash_int. *)
let march_hash_int64 (x : int64) : int64 =
  let open Int64 in
  let v = logxor x (shift_right_logical x 30) in
  let v = mul v 0xbf58476d1ce4e5b9L in
  let v = logxor v (shift_right_logical v 27) in
  let v = mul v 0x94d049bb133111ebL in
  let v = logxor v (shift_right_logical v 31) in
  logand v march_hash_mask

(* FNV-1a 64-bit over the UTF-8 bytes, matching march_hash_string. *)
let march_hash_string64 (s : string) : int64 =
  let open Int64 in
  let h = ref 0xcbf29ce484222325L in       (* 14695981039346656037 *)
  String.iter (fun c ->
      h := logxor !h (of_int (Char.code c));
      h := mul !h 0x100000001b3L            (* 1099511628211 *)
    ) s;
  logand !h march_hash_mask

let rec show_dispatch (v : value) : string =
  match v with
  | VInt n    -> string_of_int n
  | VFloat f  ->
    string_of_float f
  | VBool b   -> string_of_bool b
  | VString s -> s
  | VAtom a   -> ":" ^ a
  | VTuple vs ->
    (* Each element by its own `show` (so a user `impl Show` is honoured),
       except that a String element is quoted: see [show_elem].  The same
       text as the compiled tuple Show impls (`Show$Tuple<N>`, prelude). *)
    "(" ^ String.concat ", " (List.map show_elem vs) ^ ")"
  | _ ->
    (match type_name_of_value v with
     | Some tname ->
       (match find_impl_for "Show" v tname with
        | Some show_fn ->
          (match !apply_hook show_fn [v] with
           | VString s -> s
           | other     -> value_to_string other)
        | None -> value_to_string v)
     | None -> value_to_string v)

(** An element of a List / Option / Result / tuple: a String is quoted and
    escaped, as [value_to_string] prints it inside a record or constructor;
    anything else is its own [show_dispatch].  The prelude's container Show
    impls reach the same rule through the `__show_elem` builtin. *)
and show_elem (v : value) : string =
  match v with
  | VString _ -> value_to_string v
  | _ -> show_dispatch v

(* ------------------------------------------------------------------ *)
(* Base environment                                                    *)
(* ------------------------------------------------------------------ *)

(* ── Socket read deadlines ──────────────────────────────────────────────
   [recv_timeout_msg] is a contract shared with runtime/march_http.c
   (MARCH_RECV_TIMEOUT_MSG) and stdlib/socket.march, which matches this exact
   string to build Socket.RecvTimeout.  All three must agree, or a timeout
   silently degrades into a generic RecvFailed in one execution mode only. *)
let recv_timeout_msg = "recv: timed out"

(* Wait until [sock] is readable or [deadline] (absolute, Unix.gettimeofday
   scale) passes.  [None] means block indefinitely. *)
let tcp_wait_readable (sock : Unix.file_descr) (deadline : float option)
    : [ `Ready | `Timeout | `Error of string ] =
  match deadline with
  | None -> `Ready
  | Some t ->
    let remaining = t -. Unix.gettimeofday () in
    if remaining <= 0. then `Timeout
    else
      (try
         match Unix.select [sock] [] [] remaining with
         | [], _, _ -> `Timeout
         | _ -> `Ready
       with
       | Unix.Unix_error (Unix.EINTR, _, _) -> `Ready  (* re-poll on the next recv *)
       | Unix.Unix_error (err, _, _) -> `Error (Unix.error_message err))

(** argv the running March program should see, when the driver supplies one.

    [None] — the default, and what a bare `march f.march` still does — means
    [process_argv] falls back to the compiler process's own [Sys.argv].
    `march f.march --args a b` sets [Some ["f.march"; "a"; "b"]] so a script run
    by `forge run f.march -- a b` sees its own arguments, matching what the same
    program sees compiled and executed directly.

    It lives here rather than in eval.ml beside [ffi_shim_so] because
    [Eval_builtins] must read it, and [Eval_builtins] only opens the modules
    earlier in the include chain.  eval.ml's [include Eval_runtime] re-exports
    it, so bin/main.ml still reaches it as [March_eval.Eval.program_argv]. *)
let program_argv : string list option ref = ref None
