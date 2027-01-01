(** Borrow Inference — Pre-Perceus Analysis Pass.

    Determines which function parameters are "borrowed" — only read within
    the callee and never stored, returned, or passed to an owning position.
    Borrowed parameters need no reference-counting:
    - At call sites: no EIncRC before passing a borrowed arg that is still live
    - In callees: no EDecRC when a borrowed param goes out of scope

    The analysis uses an optimistic fixpoint iteration over the module's
    functions, starting with all RC-needing parameters marked as borrowed and
    refining until no further parameters are found to be owned.

    Runs after Defun so that closures are already explicit EAlloc nodes —
    free-variable captures are visible as constructor arguments, making them
    conservatively owning.

    The key rule:
      A use is OWNING  if the value is stored (EAlloc / ETuple / ERecord /
                         EUpdate field), returned (EAtom(AVar)), or passed to
                         an unknown callee (ECallPtr) or an owned parameter of
                         a known callee.
      A use is BORROWING if the value is used as an ECase scrutinee, an EField
                         source, or passed to a borrowed parameter of a known
                         callee.

    After convergence, [is_borrowed m fn_name idx] returns true iff parameter
    [idx] of function [fn_name] is safe to borrow. *)

module StringMap = Map.Make (String)

(** Per-function borrow modes, indexed by parameter position.
    [true] = borrowed, [false] = owned. *)
type param_modes = bool array

(** Module-level borrow map: function name → per-parameter modes. *)
type borrow_map = param_modes StringMap.t

let empty : borrow_map = StringMap.empty

(** Hardcoded borrow table for C extern functions that borrow (read-only) their
    string/heap parameters without taking ownership.  Indexed by C name *or*
    TIR builtin name (the same name appears in EApp before LLVM mangling).

    Format: (function_name, bool list) where each bool indicates whether the
    corresponding positional parameter is borrowed. *)
let extern_borrow_table : (string * bool list) list = [
  (* ── IO ─────────────────────────────────────────────────────────────────── *)
  ("march_print",   [true]);
  ("march_println", [true]);
  ("print",         [true]);   (* TIR builtin name before LLVM mangling *)
  ("println",       [true]);
    (* march_print_stderr writes the bytes and returns.  Listed as owned
       until 2026-10-12, so every IO.warn (and every line of the stderr
       logger appender) leaked the line it printed. *)
  ("print_stderr",  [true]);
    (* The path-taking file and directory builtins only read their String
       arguments (fopen / stat / remove / rename / mkdir / opendir on the
       bytes; an error copies the path into a new string).  Listed as owned
       until 2026-10-12, so every call leaked each path it was given, and
       file_write / file_append the data too.  The handle-taking ones
       (file_close, file_read_line, file_read_chunk) take an Int and stay in
       the owned list. *)
  ("file_exists",   [true]);
  ("dir_exists",    [true]);
  ("file_open",     [true]);
  ("file_read",     [true]);
  ("file_write",    [true; true]);
  ("file_append",   [true; true]);
  ("file_append_sync", [true; true]);
  (* file_open_write reads its path (fopen); file_write_handle reads its
     data (fwrite). The Int handle / mode / offset carry no RC. *)
  ("file_open_write",   [true; false]);
  ("file_write_handle", [false; true]);
  (* File.Dir: dir_open / dir_open_write read their path (open);
     file_open_at / dir_list_at read rel (openat). The Int fd / flags carry
     no RC. *)
  ("dir_open",          [true]);
  ("dir_open_write",    [true]);
  ("file_open_at",      [false; true; false]);
  ("dir_list_at",       [false; true]);
  ("file_delete",   [true]);
  ("file_symlink",  [true; true]);
  ("file_read_link", [true]);
  ("file_real_path", [true]);
  ("file_copy",     [true; true]);
  ("file_rename",   [true; true]);
  ("file_stat",     [true]);
  ("dir_mkdir",     [true]);
  ("dir_mkdir_p",   [true]);
  ("dir_rmdir",     [true]);
  ("dir_rm_rf",     [true]);
  ("dir_list",      [true]);
  ("print_line",    [true]);
  ("dist_monitor_register", [false; true; false; false]);
  ("march_dist_monitor_register_pid", [false; true; false; false]);
  ("dist_monitor_forget_node", [true]);
  ("march_dist_monitor_forget_node_str", [true]);
  (* ── Actors: the pid is a HANDLE, read but never stored or released by
     these runtime functions (audited 2026-09-14: march_send, march_kill,
     march_actor_stop, march_is_alive, march_actor_is_draining,
     march_mailbox_size, march_get_cap contain no decrc of the actor).
     Borrowing them was tried 2026-09-13 and backed out because a live actor
     then had NO reference of its own and the drop at the pid's last use freed
     it; since specs/progress/2026-09-14-live-actor-freed-by-dropping-its-last-pid.md
     the running actor holds one, so releasing the program's pids is safe.
     `send`'s MESSAGE stays owned (the runtime enqueues it). *)
  (* The list is read and a fresh one built; the closure is consumed (one
     reference per call, ours released at the end), as native_int_arr_map. *)
  ("list_stable_sort_by",  [true; false]);
  ("list_sort_by_int_key", [true; false]);
  ("march_list_stable_sort_by",  [true; false]);
  ("march_list_sort_by_int_key", [true; false]);
  ("send",              [true; false]);
    (* the ref is read, incrc'd, and returned as a NEW owned reference *)
    ("actor_reply_retain", [true]);
  ("actor_cast",        [true; false]);
  ("march_send",        [true; false]);
    (* march_actor_call reads the pid to find the target and never releases
       it; the sentinel message is released (its tag is all it needs).  Listed
       as owned until 2026-10-06, so every call leaked a reference to the
       callee's actor record, and with it the whole record once it died. *)
  ("actor_call",        [true; false]);
  ("actor_call_untyped", [true; false]);
    (* march_monitor keeps the WATCHER: its monitor node holds the reference
       the call hands over, released when the node is (on the target's
       death, on demonitor, or at once for a dead target). The target is only
       read. Listed as owning both until 2026-10-07, so every monitor leaked a
       reference to the target and the node held a raw, unowned watcher: both
       actor records outlived their actors (two per cluster session party,
       ClusterNode's RegWatch watching each session endpoint). *)
  ("monitor",           [false; true]);
    (* The named registry only reads its arguments: march_actor_register
       copies the name into the table (and a strdup into the actor's reverse
       index) and takes its own reference to the actor (march_vault_set's
       incrc); unregister and whereis look the name up.  Listed as owned
       until 2026-10-12, so every registration leaked the name string and a
       reference to the actor record, and every unregister / whereis leaked
       the name. *)
  ("actor_register",    [true; true]);
  ("actor_unregister",  [true]);
  ("actor_whereis",     [true]);
  ("kill",              [true]);
  ("march_kill",        [true]);
  ("actor_stop",        [true; false]);
  ("march_actor_stop",  [true; false]);
  (* Handle-box primitives (ocap phase 2): each only reads the box; the
     box's own count is the caller's. handle_new takes three Ints. *)
  ("handle_new",        [false; false; false]);
  ("handle_enter",      [true; false]);
  ("handle_leave",      [true]);
  ("handle_close",      [true]);
  ("handle_detach",     [true]);
  ("handle_is_closed",  [true]);
  ("handle_aux",        [true]);
  (* WebSocket sends read the socket's handle box (it owns the send queue)
     and the frame: march_ws_send / march_ws_send_queued take their own
     reference to the payload String for as long as it sits in the queue,
     and to the box for a flusher task. *)
  ("ws_send",           [true; false; true]);
  ("ws_send_queued",    [true; false; true]);
  (* ws_abort(box, code, reason) reads the box and copies the reason. *)
  ("ws_abort",          [true; false; true]);
  ("is_alive",          [true]);
  ("march_is_alive",    [true]);
  ("actor_is_draining", [true]);
  ("march_actor_is_draining", [true]);
  ("mailbox_size",      [true]);
  ("march_mailbox_size", [true]);
  ("mailbox_backlog",   [true]);
  ("march_mailbox_backlog", [true]);
  ("get_cap",           [true]);
  ("march_get_cap",     [true]);
    (* The epoch-Cap plane only reads the cap: march_send_checked,
       march_is_cap_valid and march_revoke_cap copy its (pid_index, epoch)
       words and never store or free it.  send_checked's MESSAGE is consumed
       (sent, or released on every refusal path).  Listed as owned until
       2026-10-12, so every call leaked the cap get_cap had allocated. *)
  ("send_checked",      [true; false]);
  ("is_cap_valid",      [true]);
  ("revoke_cap",        [true]);
  (* The rest of the read-only pid family, missed by the 2026-09-14 audit and
     left owned, so each call leaked one reference to its pid and a record
     ever passed to one was never freed
     (specs/progress/2026-09-24-pid-to-int-leak.md). Audited 2026-09-24:
     march_pid_index_of resolves the record's tombstone and returns its index;
     march_actor_get_int loads one word; march_actor_set_mbox_limit looks the
     meta up; march_register_supervisor writes meta fields;
     march_actor_register_child links the two METAS and activates the child
     (whose own reference march_spawn_common already took), storing only
     [spawn_clo], which stays OWNED. None stores or releases a pid. *)
  (* march_task_cancel_by_id reads the Task's pid word and stores the
     cancelled sentinel into its result word; it never stores or releases the
     Task. Owned until 2026-10-12, so `Task.await(t); task_cancel_by_id(t)`
     leaked the Task cell on every call (proc_reclaim_kill_respawn, under
     LSan: ~9,000 Tasks). *)
  ("task_cancel_by_id", [true]);
  ("march_task_cancel_by_id", [true]);
  (* task_poll only reads the Task's done and result words; it is called on
     the same handle every frame, so borrowing it keeps a poll free of
     refcount traffic. *)
  ("task_poll", [true]);
  ("march_task_poll", [true]);
  (* A CancelToken is a march_alloc'd cell (march_cancel_token_new).
     march_cancel_token_cancel / _is_cancelled only read or write its
     [cancelled] word; march_task_spawn_with_cancel_thunk takes its OWN
     reference for the spawned task (march_cancel_token_ref) and releases it
     when the task ends.  None stores or frees the caller's reference, so the
     token is borrowed by all three; the closure of task_spawn_with_cancel is
     stored, so it stays owned.  Unlisted (these are emitter arms, not
     [in_is_builtin] rows, so test_builtin_borrow_classification never asked)
     they defaulted to owned and every call leaked one reference to the token
     (specs/progress/2026-11-11-compiled-task-is-cancelled-true-before-cancel.md). *)
  ("task_cancel", [true]);
  ("task_is_cancelled", [true]);
  ("task_spawn_with_cancel", [false; true]);
  ("pid_to_int",        [true]);
  ("pid_index_of",      [true]);
  ("march_pid_index_of", [true]);
  ("actor_get_int",     [true; false]);
  ("march_actor_get_int", [true; false]);
  ("actor_set_mailbox_limit", [true; false; false]);
  ("march_actor_set_mbox_limit", [true; false; false]);
  ("register_supervisor", [true; false; false; false; false; false; false]);
  ("march_register_supervisor", [true; false; false; false; false; false; false]);
  ("register_supervisor_child", [true; true; false; false; false; false]);
  ("march_actor_register_child", [true; true; false; false; false; false]);
  (* ── Core string operations ─────────────────────────────────────────────── *)
  ("march_string_eq",          [true; true]);
  ("march_string_concat",      [true; true]);
  ("march_string_byte_length", [true]);
  ("march_string_byte_at",     [true; false]);
  ("march_string_grapheme_count", [true]);
  ("march_string_is_empty",    [true]);
  ("march_string_to_int",      [true]);
  ("march_string_to_float",    [true]);
  ("march_string_to_lowercase",[true]);
  ("march_reload_request_string",[true]);
  ("march_string_to_uppercase",[true]);
  ("march_string_trim",        [true]);
  ("march_string_trim_start",  [true]);
  ("march_string_trim_end",    [true]);
  ("march_string_reverse",     [true]);
  ("march_json_quote_string",  [true]);
  ("march_json_parse_fast",    [true; false]);
  ("march_json_encode_value",  [true]);
  (* ── 2-arg string × string ──────────────────────────────────────────────── *)
  ("march_string_contains",      [true; true]);
  ("march_cap_check_raw",        [true; true]);
  (* ocap phase 4 authority slot: set_launch, restore and push store their
     argument (consume it); enter takes its own reference. *)
  ("march_cap_set_launch",       [false]);
  ("march_cap_restore",          [false]);
  ("march_cap_push",             [false]);
  ("march_cap_enter",            [true]);
  (* cap_launch_fail writes its text to fd 2 and exits: it only reads it. *)
  ("march_cap_launch_fail",      [true]);
  (* cap_realpath only reads its path; the result is a fresh string. *)
  ("march_cap_realpath",         [true]);
  (* Task 4b, runtime/march_authority.c: every argument is only read; a value
     stored into a result is incref'd there. *)
  ("march_cap_rt_parse",         [true]);
  ("march_cap_rt_admits",        [true; true; true; true]);
  ("march_cap_rt_subset",        [true; true]);
  ("march_cap_rt_frame_layer",   [true; true]);
  ("march_cap_rt_launch_init",   [true; true]);
  ("march_cap_rt_check_layers",  [true; true; true]);
  ("march_cap_rt_check_slow",    [true; true; true]);
  ("march_string_starts_with",   [true; true]);
  ("march_string_ends_with",     [true; true]);
  ("march_string_split",         [true; true]);
  ("march_string_split_first",   [true; true]);
  ("march_string_index_of",      [true; true]);
  ("march_string_last_index_of", [true; true]);
  ("march_string_to_codepoints", [true]);
  (* ── 3-arg string × string × string ────────────────────────────────────── *)
  ("march_string_replace",     [true; true; true]);
  ("march_string_replace_all", [true; true; true]);
  (* ── mixed-arity: string param(s) only ─────────────────────────────────── *)
  (* slice(s, int_start, int_len)  — only s is a string *)
  ("march_string_slice",     [true; false; false]);
  (* repeat(s, int_n)  — only s is a string *)
  ("march_string_repeat",    [true; false]);
  (* join(list, sep): BOTH borrowed.  march_string_join only walks the list and
     copies bytes out of each element; it neither stores nor frees anything.
     The list was marked owned from this table's first version (724adae3, no
     recorded reason), so every list passed to string_join -- including the
     mapped list inside prelude's `impl Show(List(a))` -- leaked with its
     elements: 5 objects per `to_string` of a 2-element list.
     Guard: test/native/show_list_leak_probe.march. *)
  ("march_string_join",      [true; true]);
  (* pad_left/right(s, int_width, fill)  — s and fill are strings *)
  ("march_string_pad_left",  [true; false; true]);
  ("march_string_pad_right", [true; false; true]);
  (* ── Comparison operators ─────────────────────────────────────────────────
     Every emit path for these only READS its operands (llvm_emit_arith.ml):
     march_string_eq / march_compare_string, the inline field compare of an
     unboxed aggregate, the generated structural equality from Llvm_eq (which
     calls only other generated eq fns and those two C helpers), and
     march_poly_eq / march_poly_compare for an erased operand.  Absent from
     this table they defaulted to OWNED, so a fresh String or List compared
     once was handed over and never released: one leaked object per `==` on a
     fresh string, six per `==` on a two-element list.  Scalars are unaffected
     (no RC op is emitted for them either way).
     Guard: test/native/builtin_borrow_leak_probe.march. *)
  ("==",                   [true; true]);
  ("!=",                   [true; true]);
  ("<",                    [true; true]);
  ("<=",                   [true; true]);
  (">",                    [true; true]);
  (">=",                   [true; true]);
  (* ── TIR builtin names (pre-mangling) ───────────────────────────────────── *)
  (* [is_borrowed] is keyed by the EApp callee's TIR name, never by the C
     name, so a builtin whose TIR name differs from its C symbol must be
     listed under the TIR name.  These two were listed only as
     march_string_byte_length / march_value_to_string and leaked the argument
     of every call.  march_value_to_string takes its own +1 when it returns a
     String argument unchanged, so borrowed is correct for it too. *)
  ("string_length",        [true]);
  ("compare_string",       [true; true]);   (* march_compare_string only reads *)
  ("to_string",            [true]);
  (* Reads both; the emitter's arm (llvm_emit.ml) returns an owned String. *)
  ("__show_elem",          [true; true]);
  ("string_eq",            [true; true]);
  ("string_concat",        [true; true]);
  ("++",                   [true; true]);
  ("string_concat3",       [true; true; true]);
  ("string_byte_length",   [true]);
  (* march_string_chars builds a fresh list of fresh one-char strings and
     march_string_from_chars copies each element's bytes into a fresh string;
     neither stores nor frees its argument.  Both sat in
     [extern_owned_builtins] unaudited, so every call leaked its argument:
     the whole input list (cells + strings) for string_from_chars, which
     Bytes.from_list runs on every call — ~430 B per 3-byte Bytes.from_list,
     the bulk of an idle conduit worker's ~5 MB/min growth via depot's
     Postgres wire encoder/decoder. *)
  (* The `~H` escapers only read the hole's value: march_html_escape_ctx,
     march_html_auto_escape and their _dyn forms always return a fresh String
     and neither store nor free their argument.  Unlisted (they are not
     [in_is_builtin] rows, so test_builtin_borrow_classification never asked)
     they defaulted to OWNED, and every dynamic hole of every template leaked
     the value it interpolated -- a nested partial its whole IOList.  The
     emitter's arms (Llvm_emit_html) are written for a borrowed argument: the
     trusted pass-through takes its own reference to the String it hands
     back.  Guard: test/native/h_sigil_hole_leak_probe.march. *)
  ("html_auto_escape",     [true]);
  ("html_escape_ctx",      [true; true]);
  (* html_hole is the `~H` hole form that returns an IOList.  It borrows its
     value like the escapers above; the one arm that hands the value itself
     back (a nested IOList partial in HTML context) takes its own reference
     to it (Llvm_emit_html.emit_html_hole_static, march_html_hole_dyn). *)
  ("html_hole",            [true; true]);
  (* OWNED: march_iolist_to_string releases the tree itself, iteratively,
     after copying it.  Borrowed, the caller's synthesized IOList drop ran
     afterwards and recursed once per tree level, overflowing the native
     stack on a long `append(acc, x)` chain (the stdlib to_string it
     replaces consumed the tree level by level). *)
  ("iolist_to_string",     [false]);
  ("string_chars",         [true]);
  ("string_from_chars",    [true]);
  (* march_tcp_send_all (march_http.c) writes the String's bytes to the
     socket and returns; it never stores or releases it.  Its builtin row is
     [in_is_builtin = false], which exempts it from
     test_builtin_borrow_classification, so it silently defaulted to OWNED
     and every send leaked its payload String — one per Postgres message
     depot sends (five per parameterized query). *)
  ("tcp_send_all",         [false; true]);
  (* march_udp.c reads every String / List argument (copying addresses and
     payload bytes into the syscall) and keeps nothing. *)
  ("udp_open",             [true; false; false; false; false]);
  ("udp_resolve",          [true; false]);
  ("udp_addr_to_string",   [true]);
  ("udp_connect",          [false; true]);
  ("udp_send_batch",       [false; true; true]);
  ("udp_send_many",        [false; true]);
  ("quic_listen", [true; false; true; true; false; true; true]);
  ("quic_connect", [true; false; false; true; true; true]);
  ("quic_close", [false; false; true]);
  ("quic_write", [false; true; false]);
    (* march_http_server_bind_host copies the host's bytes into a stack
       buffer for inet_pton and keeps nothing. *)
  ("http_server_bind_host", [true]);
  ("http_send_early_hints", [true; true]);
  ("http_conn_peer",        [true]);
  ("http_conn_is_tls",      [true]);
  ("http_conn_version",     [true]);
  (* march_https.c copies or reads its path / PEM Strings (into C buffers or
     an OpenSSL context) and keeps nothing. *)
  ("http_server_tls_configure", [false; true; true; false; false]);
  ("http_server_reload_tls",    [false; true; true]);
  (* ── Vault (march_extras.c), audited 2026-10-01: every one copies its
     table/name/key into C (vault_key_cstr) and takes its OWN reference to a
     stored value (march_incrc), never storing or releasing the caller's.
     Classified owned (unaudited) they leaked each call's key -- conduit's
     `Vault.get(tbl, "paused:" ++ queue)` per poll -- and a reference to each
     stored value.  vault_update's closure stays owned: march_vault_update
     hands it to the closure's apply fn, which consumes it. ── *)
  ("vault_new",            [true]);
  ("vault_whereis",        [true]);
  ("vault_acquire_typed",  [true; true; false]);
  ("vault_set",            [true; true; true]);
  ("vault_set_ttl",        [true; true; true; false]);
  ("vault_put_new",        [true; true; true; false]);
  ("vault_incr",           [true; true; false]);
  ("vault_push_capped",    [true; true; true; false]);
  ("vault_get",            [true; true]);
  ("vault_drop",           [true; true]);
  ("vault_update",         [true; true; false]);
  ("vault_size",           [true]);
  ("vault_keys",           [true]);
  ("vault_ns_set",         [true; true; true]);
  ("vault_ns_get",         [true; true]);
  ("vault_ns_drop",        [true; true]);
  (* A write no longer releases what it displaces (march_decrc frees one
     cell, never its children): it buries it, and vault_reap hands it back to
     the typed wrapper (stdlib/vault.march) to drop at its static type;
     vault_close does the same for a retired table's contents.  Both only
     read the table and key.  specs/progress/2026-10-01-session-node-vault-tables-leak.md *)
  ("vault_reap",           [true; true]);
  ("vault_close",          [true]);
  (* march_tls_ctx_set_groups only reads the group list (OpenSSL copies it). *)
  ("tls_ctx_set_groups",   [false; true]);
  ("string_byte_at",       [true; false]);
  ("string_grapheme_count",[true]);
  ("string_is_empty",      [true]);
  ("string_to_int",        [true]);
  ("string_to_float",      [true]);
  ("float_from_string",    [true]);   (* same C function as string_to_float *)
  (* Char predicates / case maps (the march_char_ family): read the first byte of the
     argument, never store or free it; the case maps return a FRESH string.
     Every Char producer (string_chars, char_from_int, literals) hands back an
     owned or immortal reference, so borrowing is balanced. *)
  ("char_is_alpha",        [true]);
  ("char_is_uppercase",    [true]);
  ("char_is_lowercase",    [true]);
  ("char_to_uppercase",    [true]);
  ("char_to_lowercase",    [true]);
  (* The rest of the family, audited 2026-10-05: each reads data[0] and neither
     stores nor releases the String.  Left owned, every call leaked its
     argument -- Msgpack's str_to_bytes calls char_to_int once per byte of
     every string it encodes, so a cluster node leaked one object per byte of
     every name and hash in every registry frame it built. *)
  ("char_to_int",          [true]);
  ("char_is_digit",        [true]);
  ("char_is_alphanumeric", [true]);
  ("char_is_whitespace",   [true]);
  (* Hashes, MACs, signatures and base64, audited 2026-10-06: each C entry
     (march_extras.c, march_nacl.c, march_runtime.c's iolist hash) copies or
     reads its String/Bytes arguments and returns a fresh value; none stores,
     returns or releases an argument.  Left owned, every call leaked its
     input: Merkle.leaf/branch hash a fresh string per node, so the cluster
     registry's root_hash leaked one string per entry and per branch on every
     update, ~480 objects per session (specs/progress/2026-10-06-crypto-builtins-borrow.md). *)
  ("iolist_hash_fnv1a",    [true]);
  ("md5",                  [true]);
  ("sha256",               [true]);
  ("stdlib_sha256",        [true]);
  ("sha512",               [true]);
  ("stdlib_sha512",        [true]);
  ("hmac_sha256",          [true; true]);
  ("stdlib_hmac_sha256",   [true; true]);
  ("hmac_sha256_bytes",    [true; true]);
  ("pbkdf2_sha256",        [true; true; false; false]);
  ("ed25519_seed_keypair", [true]);
  ("ed25519_sign",         [true; true]);
  ("ed25519_verify",       [true; true; true]);
  ("x25519",               [true; true]);
  ("mlkem768_keypair",     [true]);
  ("mlkem768_encaps",      [true; true]);
  ("mlkem768_decaps",      [true; true]);
  ("mldsa65_keypair",      [true]);
  ("mldsa65_sign",         [true; true; true]);
  ("mldsa65_verify",       [true; true; true]);
  ("base64_encode",        [true]);
  ("stdlib_base64_encode", [true]);
  ("base64_decode",        [true]);
  ("stdlib_base64_decode", [true]);
  (* Each codec copies its input (compress_bytes_to_raw).  Unlisted, every call
     leaked it: a server lost one whole body per compressed response. *)
  ("stdlib_gzip_encode",  [true; false]);
  ("stdlib_gzip_decode",  [true]);
  ("stdlib_deflate_encode",[true]);
  ("stdlib_deflate_decode",[true]);
  ("stdlib_zstd_encode",  [true; false]);
  ("stdlib_zstd_decode",  [true]);
  ("stdlib_brotli_encode",[true; false; false]);
  ("stdlib_brotli_decode",[true]);
  ("string_to_lowercase",  [true]);
  ("reload_request",       [true]);
  ("string_to_uppercase",  [true]);
  ("string_trim",          [true]);
  ("string_trim_start",    [true]);
  ("string_trim_end",      [true]);
  ("string_reverse",       [true]);
  ("json_quote_string",    [true]);
  ("json_parse_fast",      [true; false]);
  ("json_encode_value",    [true]);
  ("string_contains",      [true; true]);
  ("cap_check_raw",        [true; true]);
  ("cap_set_launch",       [false]);
  ("cap_restore",          [false]);
  ("cap_push",             [false]);
  ("cap_enter",            [true]);
  (* ocap phase 7: the registry takes its own reference to the handler. *)
  ("mock_register",        [true]);
  ("cap_launch_fail",      [true]);
  ("cap_realpath",         [true]);
  ("cap_rt_parse",         [true]);
  ("cap_rt_admits",        [true; true; true; true]);
  ("cap_rt_subset",        [true; true]);
  ("cap_rt_frame_layer",   [true; true]);
  ("cap_rt_launch_init",   [true; true]);
  ("cap_rt_check_layers",  [true; true; true]);
  ("cap_rt_check_slow",    [true; true; true]);
  ("string_starts_with",   [true; true]);
  ("string_ends_with",     [true; true]);
  ("string_split",         [true; true]);
  ("string_split_first",   [true; true]);
  ("string_index_of",      [true; true]);
  ("string_index_of_from", [true; true; true]);
  ("string_last_index_of", [true; true]);
  ("string_to_codepoints", [true]);
  ("string_replace",       [true; true; true]);
  ("string_replace_all",   [true; true; true]);
  ("string_slice",         [true; false; false]);
  ("string_repeat",        [true; false]);
  ("string_join",          [true; true]);    (* see march_string_join above *)
  ("string_pad_left",      [true; false; true]);
  ("string_pad_right",     [true; false; true]);
  (* ── Record introspection builtins ───────────────────────────────────────
     All args are borrowed reads: the C implementations take +1 references
     (march_incrc) on any field values they alias into freshly built results
     and never consume the record/key/value arguments. *)
  ("record_keys",      [true]);
  ("record_values",    [true]);
  ("record_entries",   [true]);
  ("record_get",       [true; true]);
  ("record_has_key",   [true; true]);
  ("record_put",       [true; true; true]);
  ("record_from_list", [true]);
  (* ── NativeArray: reads borrow their array, `set` consumes it (in-place) ── *)
  ("native_u8_arr_get",    [true; false]);
  ("native_u8_arr_length", [true]);
  ("native_u8_arr_sum",    [true]);
  ("native_u8_arr_to_list",[true]);
  ("native_i32_arr_get",    [true; false]);
  ("native_i32_arr_length", [true]);
  ("native_i32_arr_sum",    [true]);
  ("native_i32_arr_to_list",[true]);
  ("native_f32_arr_get",    [true; false]);
  ("native_f32_arr_length", [true]);
  ("native_f32_arr_sum",    [true]);
  ("native_f32_arr_to_list",[true]);
  ("native_int_arr_get",    [true; false]);
  ("native_int_arr_length", [true]);
  ("native_int_arr_sum",    [true]);
  ("native_int_arr_to_list",[true]);
  ("native_float_arr_get",    [true; false]);
  ("native_float_arr_length", [true]);
  ("native_float_arr_sum",    [true]);
  ("native_float_arr_to_list",[true]);
  (* ── NativeArray readers that build a NEW result: each C function reads
     its array (or list) argument and returns a fresh allocation; none frees
     or stores it (audited 2026-10-06 against runtime/march_runtime.c and the
     DEF_NARROW_INT_ARR macro). They were classified owned (unaudited), so
     the argument's last reference was handed over and never released: an
     intermediate array in `map(map(a, f), g)` leaked on every call, and so
     did every list passed to `from_list`
     (specs/progress/2026-10-06-nativearray-builtins-leak-their-argument.md).
     The closure argument of map/map2/fold stays owned (the runtime releases
     it once after the loop), and so does fold's accumulator (it is handed
     to the callback). `set` and `sort` really consume their array and stay
     in [extern_owned_builtins]. ── *)
  ("native_int_arr_map",          [true; false]);
  ("native_float_arr_map",        [true; false]);
  ("native_f32_arr_map",          [true; false]);
  ("native_i32_arr_map",          [true; false]);
  ("native_u8_arr_map",           [true; false]);
  ("native_int_arr_map2",         [true; true; false]);
  ("native_float_arr_map2",       [true; true; false]);
  ("native_f32_arr_map2",         [true; true; false]);
  ("native_i32_arr_map2",         [true; true; false]);
  ("native_u8_arr_map2",          [true; true; false]);
  ("native_int_arr_fold",         [false; true; false]);
  ("native_float_arr_fold",       [false; true; false]);
  ("native_f32_arr_fold",         [false; true; false]);
  ("native_i32_arr_fold",         [false; true; false]);
  ("native_u8_arr_fold",          [false; true; false]);
  ("native_int_arr_from_list",    [true]);
  ("native_float_arr_from_list",  [true]);
  ("native_f32_arr_from_list",    [true]);
  ("native_i32_arr_from_list",    [true]);
  ("native_u8_arr_from_list",     [true]);
  ("bytes_from_list",             [true]);
  ("native_int_arr_min",          [true]);
  ("native_int_arr_max",          [true]);
  ("native_float_arr_min",        [true]);
  ("native_float_arr_max",        [true]);
  ("native_int_arr_sumsq_dev",    [true; false]);
  ("native_float_arr_sumsq_dev",  [true; false]);
  ("native_int_arr_to_float_arr", [true]);
  ("native_int_arr_filter_mask",  [true; true]);
  ("native_float_arr_filter_mask",[true; true]);
  ("native_float_to_f32_arr",     [true]);
  ("native_f32_to_float_arr",     [true]);
  ("native_int_to_i32_arr",       [true]);
  ("native_i32_to_int_arr",       [true]);
  ("native_int_to_u8_arr",        [true]);
  ("native_u8_to_int_arr",        [true]);
  ("native_i32_to_f32_arr",       [true]);
  ("native_u8_to_f32_arr",        [true]);
  (* ── TypedArray: every builtin reads the array (and from_list its list,
     filter its mask) and never stores or frees
     it; whatever it copies into a fresh array or list gets its own
     reference (the march_typed_array_ family), so the source is borrowed and the
     caller drops it after its last use.  The closure of map/fold, fold's
     accumulator and set's new element are consumed (stored, or released
     by the call), so they stay owned; so does create, whose only heap
     parameter is the default value it stores (in [extern_owned_builtins]).  Every producer of a TypedArray
     returns a fresh, owned array, and get/to_list hand out their own
     reference to an element, so nothing hands these builtins an unowned
     reference.  Until 2026-10-07 all but slice were in
     [extern_owned_builtins], unaudited: the array or list passed in was
     never released, ~5 objects per `typed_array_length(typed_array_from_list(..))`
     (specs/progress/2026-10-06-typed-array-builtins-leak-their-argument.md). ── *)
  ("typed_array_from_list", [true]);
  ("typed_array_to_list",   [true]);
  ("typed_array_length",    [true]);
  ("typed_array_get",       [true; false]);
  ("typed_array_set",       [true; false; false]);
  ("typed_array_slice",     [true; false; false]);
  ("typed_array_map",       [true; false]);
  ("typed_array_filter",    [true; true]);
  ("typed_array_fold",      [true; false; false]);
  (* ── dns_resolve: march_dns_resolve copies the host's bytes into a stack
     buffer for getaddrinfo and never stores or frees the String.  Before it
     had a codegen-table row (2026-09-25) it was on no list and defaulted to
     OWNED, so every call leaked its host argument. ── *)
  ("dns_resolve",          [true]);
  ("march_dns_resolve",    [true]);
  (* ── Logger / http_fetch: explicit codegen rows since 2026-09-26
     (specs/progress/2026-09-26-same-named-builtin-abi-audit.md).  Each C
     function below only READS its heap arguments -- dispatch/write print
     them, the module-level functions copy the name's bytes into their own
     table, the appender entries and http_fetch are native no-ops -- so the
     caller keeps ownership.  Before the rows they were on no list and
     defaulted to OWNED: every call leaked its Strings (and dispatch its
     whole field list).  logger_add_field and logger_add_context STORE both
     arguments and stay in [extern_owned_builtins]; since 2026-09-28 so does
     logger_register_appender (the runtime keeps the name and the callback
     until the appender is replaced, removed or cleared). ── *)
  (* ── get_actor_field: march_get_actor_field (march_extras.c) only reads
     the pid's shape and the name's bytes, and returns an immediate field or
     None, never a heap value.  It was OWNED until 2026-09-28, so every call
     leaked one reference to the probed actor record, which could then never
     be freed (test/native/pid_to_int_leak_probe.march). ── *)
  ("get_actor_field",           [true; true]);
  (* __panic_site keeps its String literal without a reference (literals are
     immortal) and reads nothing else. *)
  ("__panic_site",              [true; true; true; true]);
  (* march_assert_fail copies its three Strings into the report it panics
     with; march_test_header keeps its literal without a reference. *)
  ("__assert_fail",             [true; true; true]);
  ("__test_header",             [true]);
  ("march_get_actor_field",     [true; true]);
  ("logger_write",              [true; true; true; true]);
  ("logger_dispatch",           [true; true; true; true]);
  ("logger_remove_appender",    [true]);
  ("logger_set_module_level",   [true; false]);
  ("logger_clear_module_level", [true]);
  ("logger_module_level",       [true]);
  ("http_fetch",                [true; true; true; true]);
  (* ── HTTP, TCP and TLS clients: each of these only READS its heap arguments
     (audited 2026-12-22).  The connects hand the host's bytes to getaddrinfo
     or OpenSSL, which copy them; the serializer and the parser build new
     Strings; the TLS contexts build OpenSSL state from the paths and the ALPN
     list; tls_write sends the bytes.  They sat in [extern_owned_builtins],
     so each request leaked its host, path, header list and raw text.
     specs/progress/2026-12-22-http-stream-request-compiled-panics.md ── *)
  ("tcp_connect",            [true; false]);
  ("tcp_connect_timeout",    [true; false; false]);
  ("unix_connect",           [true]);
  ("http_serialize_request", [true; true; true; true; true; true]);
  ("http_parse_response",    [true]);
  ("tls_client_ctx",         [true; true; false; false]);
  ("tls_server_ctx",         [true; true; true; true; false]);
  ("tls_connect",            [false; false; true]);
  ("tls_write",              [false; true]);
  (* ── Process: every march_process_* function only READS its heap arguments
     (audited 2026-09-29).  env/set_env copy the Strings' bytes into stack
     buffers; spawn_sync/spawn_lines/spawn_async walk the command and args
     list into a malloc'd argv they free themselves; read_line, write,
     kill_proc and wait_proc load the LiveProcess's pid and slot words and
     never store or release the cell.  Until then the family sat in
     [extern_owned_builtins]: each spawn leaked its args list, and each
     handle use consumed a reference nothing released, so the LiveProcess
     cell every spawn_async returns could never be freed.  The only producer
     of a LiveProcess is spawn_async, which returns it fresh and owned.
     specs/progress/2026-09-29-process-spawn-async-leaks-live-process.md ── *)
  ("process_env",         [true]);
  (* observe_query only reads its request line (runtime/march_observe_snapshot.c). *)
  ("observe_query",       [true]);
  ("process_set_env",     [true; true]);
  ("process_spawn_sync",  [true; true]);
  ("process_spawn_inherit", [true; true]);
  ("process_spawn_lines", [true; true]);
  ("process_spawn_async", [true; true]);
  ("process_read_line",   [true]);
  ("process_write",       [true; true]);
  ("process_kill_proc",   [true]);
  ("process_wait_proc",   [true]);
  (* ── Synthetic C names used directly in lower.ml wrappers ──────────────── *)
  ("march_compare_string", [true; true]);
  ("march_hash_string",    [true]);
  ("march_hash_atom",      [true]);
  (* Show$Atom.show's body: the generated @march_atom_to_string looks a nullary
     atom's (odd) word up in a name table, which every refcount entry point
     skips, and renders a payload atom's cell into a new String. *)
  ("atom_to_string",       [true]);
  (* Show$String.show's body.  march_value_to_string BORROWS: on a genuine
     String it takes its own +1 (march_incrc) before aliasing the input into the
     result, and every other representation it builds a fresh string.  It never
     consumes the argument, so the caller keeps ownership. *)
  ("march_value_to_string", [true]);
]

(** Builtins that borrow EVERY argument, at any arity.

    [extern_borrow_table] is a fixed-length list per name, which cannot say
    "all of them" for a variadic builtin: [List.nth_opt] past the end answers
    [None], i.e. NOT borrowed, so Perceus would treat the call as consuming
    those arguments and emit no drop for them.  For [string_concat_n], whose C
    implementation borrows all its parts, that leaks every operand past the
    third. *)
let all_args_borrowed_builtins = [ "string_concat_n"; "html_render"; "hb_render" ]

let ends_with ~(suffix : string) (s : string) : bool =
  let sl = String.length suffix and n = String.length s in
  n >= sl && String.sub s (n - sl) sl = suffix

(** True for a SIMD vector builtin ([simd_f32x4_add], [simd_u8x16_sum], …).

    Every one of them READS its vector operands: they lower to LLVM vector
    instructions in [Llvm_emit_simd], not to a C call that could store or free
    anything, and the only heap object in sight is the [march_simd_alloc] box a
    call site makes when a vector crosses a [ptr] slot.  Classifying them owned
    — the pre-2026-09-16 default — made every function that merely reads its
    vector parameter own it, so nobody released that box: one leaked 32-byte
    cell per call to any non-TCO callee with a vector parameter
    (specs/todos/2026-08-12-simd-nontco-vector-param-leak.md).

    Matched by name rather than listed: the grid is 127 names across five lane
    types, and a list would rot the moment a lane type gains an operation.  The
    prefix is minted by [Defun]'s builtin table, which is the same source the
    arity grid comes from. *)
let is_simd_builtin (fn_name : string) : bool =
  let p = "simd_" in
  String.length fn_name > String.length p
  && String.sub fn_name 0 (String.length p) = p
  (* …except [simd_<lane>_store], which CONSUMES its array: it follows the
     FBIP contract of [native_f32_arr_set] (rc==1 -> store in place and hand
     the same array back; rc>1 -> copy and release the original), so its
     first parameter is owned.  Classifying it borrowed made the caller drop
     an array the store had already handed back, and broke simd_vector_mem
     ("native_f32_arr_get: index 2 out of bounds (len=0)"), simd_vector_core
     and native_arr_map_inline_vectorize.

     [simd_<lane>_load] is NOT excluded: it lowers to a bounds check and a
     plain vector load ([Llvm_emit_simd]'s "load" arm) that neither stores
     nor frees the array, exactly like [native_<w>_arr_get] in
     [extern_borrow_table].  It was excluded together with [_store] until
     2026-10-11, and owned-but-never-released meant Perceus dup'd the array
     before every load and nothing dropped it: a +1 atomic RC op per load in
     every index loop (the per-iteration overhead of
     specs/todos/2026-08-11-march-index-loop-per-iteration-overhead.md) and an
     array that could never be freed once loaded from.  Guard: the
     codegen test "simd load borrows its array". *)
  && not (ends_with ~suffix:"_store" fn_name)

(** Builtins with a heap ([ptr]) parameter that are deliberately OWNED: each
    either consumes its argument (it stores or frees it -- e.g. [send]'s
    message) or has not been audited yet and keeps the
    pre-2026-09-13 default.

    Every [in_is_builtin] row of [Llvm_builtins.builtins] with a [ptr]
    parameter must appear in exactly one of [extern_borrow_table],
    [all_args_borrowed_builtins] or this list; test_builtin_borrow_classification
    fails otherwise.  Before that guard, an unlisted builtin silently defaulted
    to owned, and every read-only one (`==`, `string_length`) leaked the
    argument of each call.

    Moving a name from here to [extern_borrow_table] needs two checks, not
    one: that its C implementation neither stores nor frees the argument, AND
    that nothing hands it a reference it does not own.  The second is not
    hypothetical: [typed_array_get] returned array elements without a
    reference, which only stayed balanced while `==` consumed them.  Actor pids
    were that case until 2026-09-14: every pid-producing builtin now returns an
    OWNED reference (pid_of_int, self, actor_whereis, spawn) and the running
    actor holds one of its own, so the read-only actor family moved to
    [extern_borrow_table] — see
    specs/progress/2026-09-14-pid-ownership-settled-send-borrows-self-owned.md. *)
let extern_owned_builtins : string list = [
    (* RingBuf is always_linear and every ring_buf_* builtin CONSUMES the
       buffer and hands it back rc-neutrally (Part C, Phase C2; the full
       contract table is in the plan). For a Lin variable Perceus emits no RC
       op either way; the table matters on the unrestricted paths -- a user
       record's field projection, where Perceus dups a borrowed field before
       a consuming position -- so the C bodies and this classification must
       agree: push/clear return the same cell, the readers return it inside a
       fresh pair, to_list/drop release it. The element of push was already
       owned (stored without an incref). *)
    "ring_buf_push"; "ring_buf_pop"; "ring_buf_get"; "ring_buf_peek_oldest";
    "ring_buf_peek_newest"; "ring_buf_size"; "ring_buf_cap"; "ring_buf_clear";
    "ring_buf_snapshot"; "ring_buf_to_list"; "ring_buf_drop";
    (* delivery_failed_watch stores its closure in the runtime's hook slot
       (march_delivery_failed_watch), releasing the one it replaces. *)
    "delivery_failed_watch";
    (* logger_register_appender stores its name and callback in the runtime's
       appender registry (march_logger_register_appender), releasing both
       when the entry is replaced, removed or cleared. *)
    "logger_register_appender";
    (* diag_observe keeps its callback in the crash-observer registry until
       diag_unobserve; diag_context_set keeps the context list on the proc,
       releasing the one it replaces (march_runtime.c, "Diagnostics: crash
       observers"). *)
    "diag_observe"; "diag_context_set";
    (* actor_inspect_store keeps its String in the proc's inspect_out slot
       until the actor loop sends it as the reply (observe plan R4). *)
    "actor_inspect_store";
    "panic_"; "unreachable_"; "todo_";
    "list_append"; "list_concat";
    "bytes_to_u8_arr"; "u8_arr_to_bytes";
    "remote_register_stub"; "remote_check"; "remote_invoke";
    "logger_add_context"; "logger_add_field"; "spawn";
    "spawn_supervised"; "actor_reply"; "actor_reply_untyped"; "actor_abandon";
    "actor_send_after"; "actor_cancel_timer"; "http_server_spawn_n";
    (* stores its pipeline closure for the whole server run (march_https.c) *)
    "http_server_plain_listener"; "http_server_add_listener";
    "file_close"; "file_read_line"; "file_read_chunk";
    (* typed_array_create STORES its default value in every slot: the
       transferred reference fills the first, each other slot takes its own
       (march_typed_array_create).  Owned, not borrowed: for a Float default
       the call site boxes a fresh cell (builtin_boxed_generic_params_tbl)
       and releases nothing after a builtin call, so a borrowed parameter
       would strand that box. *)
    "typed_array_create";
    "native_int_arr_set"; "native_int_arr_sort";
    "native_float_arr_set"; "native_float_arr_sort";
    "native_f32_arr_set"; "native_f32_arr_sort";
    "native_i32_arr_set"; "native_i32_arr_sort";
    "native_u8_arr_set"; "native_u8_arr_sort";
    "csv_open"; "csv_next_row"; "csv_close"; "own"; "mint_cap";
    "cap_impl"; "cap_dict";
    "register_resource";
    "register_actor_on_stop";
    (* Observe plan R4: registration reads two static closures; the inspect
       request reads the pid (march_actor_inspect never consumes it).
       actor_inspect_store is in [extern_owned_builtins]: it keeps its String. *)
    "register_actor_inspect"; "actor_inspect";
]

(** True iff parameter [idx] of C extern / TIR builtin [fn_name] is borrowed
    according to the hardcoded ABI table.  Used as a fallback in [is_borrowed]
    when the function is not a March-defined function. *)
let is_extern_borrowed (fn_name : string) (param_idx : int) : bool =
  if List.mem fn_name all_args_borrowed_builtins || is_simd_builtin fn_name then true
  else
  match List.assoc_opt fn_name extern_borrow_table with
  | Some borrows ->
    (match List.nth_opt borrows param_idx with Some b -> b | None -> false)
  | None -> false

(** True iff parameter [idx] of [fn_name] is marked borrowed in [m].
    Falls back to [is_extern_borrowed] for C externs / TIR builtins not
    present in the March borrow map. *)
let is_borrowed (m : borrow_map) (fn_name : string) (idx : int) : bool =
  match StringMap.find_opt fn_name m with
  | Some modes -> idx < Array.length modes && modes.(idx)
  | None -> is_extern_borrowed fn_name idx

(* Borrow-inference eligibility is [Rc_types.borrow_eligible] — NOT the same
   predicate as [Rc_types.needs_rc] (Perceus's RC-op emission question):
   they deliberately diverge on TFn / bare TVar / TTuple / TRecord. See
   Rc_types's module doc for the contract and fix history. *)

(* ── Scalar-only variant types ───────────────────────────────────────────

   [field_escape_owns] below marks a parameter OWNED as soon as any field
   extracted from it is used in an owning position.  Its rationale is entirely
   about HEAP fields: pattern-match extraction hands out a field's value
   without incrementing its refcount, so if that field then escapes, the
   caller holds an aliased pointer it does not own, and the next read of the
   parent double-frees or use-after-frees the child.

   For a variant type whose EVERY constructor's EVERY declared field is a
   scalar — Int, Float, Bool, Unit, or the interned-i64 Atom — no extracted
   field can be a pointer, and the hazard cannot arise: `a + b` on two Int
   fields is not an aliasing question at all.  Before this table such a type
   (`Big(Int, Int, Int, Int, Int)`, `Hit(Bool, Int, Int)`, an enum with
   payloads) was inferred `own` the moment its fields met any builtin, since
   [is_borrowed] has no entry for `+`.  That is not merely a missed
   optimisation: being owned is what makes [Perceus] emit a `dec_rc` on the
   parameter inside the callee, which is what stops [Escape] from ever
   stack-promoting such a value at a call site (a stack cell has rc = 0).

   Kept as a module-level table set once per [infer_module] rather than
   threaded through [owned_in]'s fifteen recursive call sites — the same
   shape, and the same trade, as [Repr]'s unboxed registry.  Empty by
   default, so a caller that never runs [infer_module] gets the previous
   behaviour. *)
let _scalar_only : (string, unit) Hashtbl.t = Hashtbl.create 16

let is_scalar_field_ty : Tir.ty -> bool = function
  | Tir.TInt | Tir.TFloat | Tir.TBool | Tir.TUnit -> true
  (* Not Atom: a payload atom (`:ok(s)`) is a refcounted cell. *)
  | _ -> false

let set_scalar_only_types (type_defs : Tir.type_def list) : unit =
  Hashtbl.reset _scalar_only;
  List.iter (function
      | Tir.TDVariant (name, ctors)
        when List.for_all (fun (_, fields) ->
            List.for_all is_scalar_field_ty fields) ctors ->
        Hashtbl.replace _scalar_only name ()
      | _ -> ()) type_defs

(** True iff [ty] is a variant every one of whose constructor fields is a
    scalar — see the section comment. *)
let is_scalar_only_ty : Tir.ty -> bool = function
  | Tir.TCon (name, _) -> Hashtbl.mem _scalar_only name
  | _ -> false

(* ── Per-field scalar resolution ──────────────────────────────────────────

   [_scalar_only] answers "can ANY field of this type be a pointer"; a MIXED
   type (`Node(Int, Tree)`) answers yes, so an `Int` field meeting `+` still
   marked the whole parameter owned.  This table answers the per-FIELD
   question instead: is the [i]th field of constructor [C] of the scrutinee's
   type a scalar.  [br_vars] carry a placeholder type (see the
   [field_escape_owns] comment), so the answer comes from the scrutinee's
   [TCon (name, args)] plus the declaration, with the declaration's type
   variables bound to [args] in first-appearance order -- the same rule
   [Llvm_toplevel.build_ctor_info] uses to fill [type_params] for codegen.

   Conservative wherever it cannot be sure: an unknown or non-[TCon]
   scrutinee type, an unknown constructor, an arity mismatch, or an argument
   count that does not match the parameters all answer "not scalar".  A type
   name declared more than once (the same short name in two modules) is
   scalar at a position only if EVERY declaration of it says so. *)
type variant_decl = {
  vd_params : string list;
  vd_ctors  : (string * Tir.ty list) list;
}

let _variant_decls : (string, variant_decl list) Hashtbl.t = Hashtbl.create 64

let type_params_in_order (ctors : (string * Tir.ty list) list) : string list =
  let seen = Hashtbl.create 4 in
  let params = ref [] in
  let rec collect = function
    | Tir.TVar n ->
      if not (Hashtbl.mem seen n) then begin
        Hashtbl.add seen n (); params := n :: !params
      end
    | Tir.TCon (_, args) -> List.iter collect args
    | Tir.TFn (ps, r) -> List.iter collect ps; collect r
    | Tir.TTuple ts -> List.iter collect ts
    | Tir.TPtr t -> collect t
    | _ -> ()
  in
  List.iter (fun (_, fields) -> List.iter collect fields) ctors;
  List.rev !params

let set_variant_decls (type_defs : Tir.type_def list) : unit =
  Hashtbl.reset _variant_decls;
  List.iter (function
      | Tir.TDVariant (name, ctors) ->
        let d = { vd_params = type_params_in_order ctors; vd_ctors = ctors } in
        let prev = Option.value ~default:[] (Hashtbl.find_opt _variant_decls name) in
        Hashtbl.replace _variant_decls name (d :: prev)
      | _ -> ()) type_defs

(** True iff field [idx] of constructor [ctor] (a branch of [n_fields]
    binders) is a scalar under scrutinee type [scrut_ty] -- see the section
    comment.  [ctor] may be bare or qualified with the type name. *)
let ctor_field_is_scalar (scrut_ty : Tir.ty) (ctor : string) (n_fields : int)
    (idx : int) : bool =
  match scrut_ty with
  | Tir.TCon (type_name, args) ->
    let bare =
      let pre = type_name ^ "." in
      let lp = String.length pre in
      if String.length ctor > lp && String.sub ctor 0 lp = pre
      then String.sub ctor lp (String.length ctor - lp) else ctor
    in
    (match Hashtbl.find_opt _variant_decls type_name with
     | None | Some [] -> false
     | Some decls ->
       List.for_all (fun d ->
           match List.assoc_opt bare d.vd_ctors with
           | Some fields when List.length fields = n_fields ->
             (match List.nth_opt fields idx with
              | Some (Tir.TVar p) ->
                (* A type parameter: scalar only through a concrete argument. *)
                List.length d.vd_params = List.length args
                && (match List.assoc_opt p (List.combine d.vd_params args) with
                    | Some t -> is_scalar_field_ty t
                    | None -> false)
              | Some t -> is_scalar_field_ty t
              | None -> false)
           | _ -> false) decls)
  | _ -> false

(** True iff atom [a] is a reference to the variable named [name]. *)
let atom_is (name : string) : Tir.atom -> bool = function
  | Tir.AVar v -> String.equal v.Tir.v_name name
  | _ -> false

(** [list_any_idx f xs] — true iff [f i xs[i]] holds for some index [i]. *)
let list_any_idx (f : int -> 'a -> bool) (xs : 'a list) : bool =
  let rec go i = function
    | []     -> false
    | x :: t -> if f i x then true else go (i + 1) t
  in
  go 0 xs

(** Returns true iff [e] contains an [EAlloc(TCon(ctor_name, _), _)] where
    [ctor_name] starts with [base_type ^ "."]. This detects "reconstruct"
    patterns where a case branch allocates a same-type constructor, indicating
    an FBIP reuse opportunity that requires ownership of the scrutinee.
    This deliberately does NOT compare constructor arities: it only gates an
    OWNERSHIP decision (own the scrutinee so FBIP *may* reuse it), never a
    memory-reuse size — [Perceus.same_arity] performs the size-safety check
    on the $fbip$-encoded field count at the actual reuse site.  A false
    positive here costs an extra inc/dec pair, not memory safety. *)
let rec has_matching_alloc (base_type : string) (e : Tir.expr) : bool =
  let prefix = base_type ^ "." in
  let prefix_len = String.length prefix in
  let matches_type name =
    String.length name >= prefix_len
    && String.sub name 0 prefix_len = prefix
  in
  match e with
  | Tir.EAlloc (Tir.TCon (name, _), _) -> matches_type name
  (* TRMC's hole allocation is the same reconstruct shape (Perceus_fbip pairs
     it with the scrutinee's drop as `reuse_hole`).  Missing it went unnoticed
     while any extracted field meeting an owning use forced ownership anyway;
     with that decided per field, `map`/`append` over an `Int` list would
     otherwise be inferred borrowed and lose the in-place reuse. *)
  | Tir.EAllocHole (_, Tir.TCon (name, _), _, _) -> matches_type name
  | Tir.ELet (_, e1, e2) | Tir.ESeq (e1, e2) ->
    has_matching_alloc base_type e1 || has_matching_alloc base_type e2
  | Tir.ECase (_, branches, default) ->
    List.exists (fun br -> has_matching_alloc base_type br.Tir.br_body) branches
    || Option.fold ~none:false ~some:(has_matching_alloc base_type) default
  | Tir.ELetRec (fns, body) ->
    has_matching_alloc base_type body
    || List.exists (fun fn -> has_matching_alloc base_type fn.Tir.fn_body) fns
  | _ -> false

(** True iff [ty] is a defunctionalised closure environment struct (its ctor
    name is minted as ["$Clo_…"] by defun.ml).  Used to distinguish a closure
    allocation from an ordinary data allocation.

    Wave 3 Task 3 scoping note: [fn_kind] lives on [Tir.fn_def], but this
    predicate checks a [Tir.ty] (a [TCon] struct-type name from an EAlloc) —
    there is no fn_def in play here at all, so there is no flag to assert
    this against. defun.ml's [lift_lambda] mints the closure struct's TCon
    name (["$Clo_" ^ fn_name ^ "$" ^ uid]) and the [FnApply]-tagged apply
    fn_def's name (["fn_name$apply$uid"]) together from the same [lam_uid],
    so the two ARE correlated in principle — but asserting that correlation
    here would mean re-deriving and parsing the uid back out of the type
    name, which is exactly the kind of fragile re-derivation this task
    exists to eliminate, not add. Left unconverted; see the task report. *)
let is_clo_struct_ty : Tir.ty -> bool = function
  | Tir.TCon (n, _) -> Tir_names.is_clo_struct n
  | _ -> false

(** True iff the closure variable [clo] ESCAPES the current function in [e] —
    i.e. it is returned, stored in another allocation/record, or passed as a
    DATA argument to a call.  It does NOT escape when it is only:
    - the CALLEE of an indirect call ([ECallPtr(clo, …)]) — a local invocation
      (join points, immediately-applied lambdas), or
    - the thunk argument of [__try_call] / [__try_call_val], which invoke it and
      free it within the call (march_decrc, march_runtime.c) without retaining it.
    A non-escaping closure does not transfer ownership of its captured free
    variables to any longer-lived value — so those captures are borrowing dups
    (Perceus IncRC's them for the closure's owned ref, perceus.ml:425), not
    ownership transfers of the caller's reference.

    Wave 3 Task 3 scoping note on [is_try]: [__try_call]/[__try_call_val] are
    typecheck/eval BUILTINS (typecheck.ml's builtin type table, eval.ml's
    VBuiltin registrations) — they are never lowered to a TIR [fn_def], so no
    [fn_kind] flag exists for them to be checked against (a lookup by this
    name in any fn_def table would always miss). This check is call-target
    dispatch on a hardcoded builtin name, the same shape as the
    "task_spawn_steal"/"actor_reply" name checks elsewhere in this pipeline
    — not a synthesis-role classification — so there is nothing to convert
    or assert here; left as name-checking, unconverted. *)
let rec closure_escapes (clo : string) (e : Tir.expr) : bool =
  let is_try = Tir_names.is_try_call in
  match e with
  | Tir.EAtom a -> atom_is clo a                              (* returned *)
  | Tir.EAlloc (_, args) | Tir.EStackAlloc (_, args) | Tir.ETuple args ->
    List.exists (atom_is clo) args                           (* stored in a structure *)
  (* An FBIP-reused cell stores its arguments exactly as a fresh one does.
     [Drop.owning_apply_fns] runs AFTER Perceus inserted [EReuse], so without
     this arm a closure stored by `reuse x as Seq(clo)` read as non-escaping,
     the closure type was declined, and its captures leaked on every call
     ([Seq.map]/[filter]/[concat] built through a reused [Seq] cell).  The
     pre-FBIP callers ([owned_in]) never see an [EReuse]. *)
  | Tir.EReuse (_, _, args) | Tir.EAllocHole (_, _, args, _) ->
    List.exists (atom_is clo) args
  | Tir.ERecord fields -> List.exists (fun (_, a) -> atom_is clo a) fields
  | Tir.EUpdate (_, fields) -> List.exists (fun (_, a) -> atom_is clo a) fields
  | Tir.ECallPtr (fn_a, args) ->
    (match fn_a with
     (* __try_call / __try_call_val lower to an ECallPtr whose thunk is the
        ARGUMENT; they invoke it and free it within the call (march_decrc) without
        retaining it — so passing [clo] there is NOT an escape. *)
     | Tir.AVar v when is_try v.Tir.v_name -> false
     (* Otherwise: [clo] as the CALLEE ([fn_a]) is a local invocation (join
        points, immediately-applied lambdas) — not an escape; [clo] as a DATA
        ARGUMENT escapes. *)
     | _ -> List.exists (atom_is clo) args)
  | Tir.EApp (callee, args) ->
    (* __try_call* consume-and-free the thunk locally → not an escape. Any other
       call receiving [clo] as a data argument is treated as an escape. *)
    if is_try callee.Tir.v_name then false else List.exists (atom_is clo) args
  | Tir.ELet (v, e1, e2) ->
    closure_escapes clo e1
    || (not (String.equal v.Tir.v_name clo) && closure_escapes clo e2)
  | Tir.ELetRec (fns, body) ->
    closure_escapes clo body
    || List.exists (fun fn -> closure_escapes clo fn.Tir.fn_body) fns
  | Tir.ECase (_, branches, default) ->
    List.exists (fun br -> closure_escapes clo br.Tir.br_body) branches
    || Option.fold ~none:false ~some:(closure_escapes clo) default
  | Tir.ESeq (e1, e2) -> closure_escapes clo e1 || closure_escapes clo e2
  | _ -> false

(** A native array: its set and sort builtins write in place when they hold
    the only reference ([march_native_*_arr_set]: rc==1 stores in place and
    hands the same array back; rc>1 copies). *)
let is_native_array_ty (ty : Tir.ty) : bool =
  match ty with
  | Tir.TCon (("NativeIntArr" | "NativeFloatArr" | "NativeF32Arr" | "NativeI32Arr" | "NativeU8Arr"), []) -> true
  | _ -> false

(** A native array, or a record that holds one in a field, at any depth
    ([{ st : { cells : NativeIntArr, .. }, .. }]).  A record that is itself a
    field of another record is in the same position as an array field: read
    out of a borrowed owner it has two references, and a set on its array
    copies the whole array.  Records only: a variant or tuple holding an
    array keeps the classification it had. *)
let rec holds_native_array (ty : Tir.ty) : bool =
  is_native_array_ty ty
  || (match ty with
      | Tir.TRecord fields -> List.exists (fun (_, t) -> holds_native_array t) fields
      | _ -> false)

(** Whether [e] hands a native array to a call: a variable of native-array
    type as a call argument (the set/sort builtins and their stdlib wrappers
    consume it).  See Perceus's [dup_owned_field] and
    [insert_owned_aggregate_param_drops]'s early release. *)
let rec consumes_native_array (e : Tir.expr) : bool =
  let arr = function
    | Tir.AVar w -> holds_native_array w.Tir.v_ty
    | _ -> false in
  match e with
  | Tir.EApp (_, args) -> List.exists arr args
  | Tir.ECallPtr (_, args) -> List.exists arr args
  | Tir.ELet (_, e1, e2) | Tir.ESeq (e1, e2) -> consumes_native_array e1 || consumes_native_array e2
  | Tir.ECase (_, brs, def) ->
    List.exists (fun (br : Tir.branch) -> consumes_native_array br.Tir.br_body) brs
    || Option.fold ~none:false ~some:consumes_native_array def
  | Tir.ELetRec (fns, body) ->
    consumes_native_array body || List.exists (fun f -> consumes_native_array f.Tir.fn_body) fns
  | _ -> false

(** Returns true iff [name] has at least one *owning* use in [e].

    An owning use is any position where the value is stored, returned, or
    passed to a callee that is itself not known to borrow that parameter.
    Uses that only read the value (ECase scrutinee, EField source, EApp at a
    borrowed position, EReuse source) are considered borrowing.

    [bm] is the current (possibly incomplete) borrow map used for inter-
    procedural queries; it improves across fixpoint iterations. *)
let rec owned_in (name : string) (bm : borrow_map) (e : Tir.expr) : bool =
  match e with
  (* A native-array field read out of [name] and then consumed
     ([let lanes = r.lanes in .. set_int(lanes, i, v) ..]) makes [name]
     owned.  Borrowed, the caller keeps [r] and so a second reference to
     the array, and every set copies the whole array.  Owned, Perceus gives
     the field its own reference and releases [r] after its last read, so a
     record the caller handed over whole leaves the array with one reference
     and the set writes in place (Perceus [dup_owned_field]). *)
  | Tir.ELet (v, Tir.EField (Tir.AVar src, _), e2)
    when String.equal src.Tir.v_name name
         && not (String.equal v.Tir.v_name name)
         && holds_native_array v.Tir.v_ty
         && owned_in v.Tir.v_name bm e2 ->
    true

  (* ── Atoms ────────────────────────────────────────────────────────────── *)
  | Tir.EAtom (Tir.AVar v) ->
    (* Value is returned directly — owning *)
    String.equal v.Tir.v_name name
  | Tir.EAtom _ -> false

  (* ── Storage ──────────────────────────────────────────────────────────── *)
  | Tir.EAlloc (_, args) | Tir.EStackAlloc (_, args) | Tir.ETuple args ->
    List.exists (atom_is name) args

  | Tir.ERecord fields ->
    List.exists (fun (_, a) -> atom_is name a) fields

  | Tir.EUpdate (base, fields) ->
    (* The new field values are stored.  The base is only read, but it counts
       as owned so that a function whose parameter is updated releases it
       itself: [Drop.update_in_place] then sees the release beside the update
       and writes the dying record's own cell.  Borrowed, the release is in
       the caller and every update copies the record.

       Not for a base of unknown type (a TVar): its layout is not known, so
       it is never updated in place, and Perceus releases no TVar parameter,
       so an owned one would be released by nobody. *)
    (Pass_switch.on "update-in-place" && atom_is name base
     && (match Tir_names.atom_ty base with Tir.TVar _ -> false | _ -> true))
    || List.exists (fun (_, a) -> atom_is name a) fields

  (* ── Calls ────────────────────────────────────────────────────────────── *)
  | Tir.ECallPtr (fn_a, args) ->
    (* Unknown callee — conservative: any arg use is owning *)
    atom_is name fn_a || List.exists (atom_is name) args

  | Tir.EApp (callee, args) ->
    (* Known callee — owning iff the corresponding parameter is NOT borrowed *)
    list_any_idx (fun i a ->
      atom_is name a && not (is_borrowed bm callee.Tir.v_name i)
    ) args
    (* Note: using [name] as the callee function itself is not a data-owning
       use — it is just an indirect reference, treated as borrowing. *)

  (* ── Binding forms ────────────────────────────────────────────────────── *)
  (* Pure alias [let v = name in e2]: [v] carries [name]'s value forward with
     no refcount change.  Whether [name] is *owned* therefore depends solely on
     whether the alias [v] escapes in [e2] — NOT on the alias binding itself.
     Treating the rhs [EAtom(AVar name)] as an owning use (the generic [ELet]
     case below would, via the [EAtom(AVar)]="returned" rule) falsely marks the
     source owned.  Lower emits exactly this for destructured fields
     (`let p = $f1 in …`, often behind sibling field/join-point bindings), which
     over-owned linear-search helpers (table_get/tget) — making them consume the
     list and corrupt callers that reuse it after the search (Toml
     set_nested/table_has).  Honour shadowing: if [v] shadows [name], [name] is
     no longer in scope in [e2]. *)
  | Tir.ELet (v, Tir.EAtom (Tir.AVar src), e2)
    when String.equal src.Tir.v_name name
         && not (String.equal v.Tir.v_name name) ->
    owned_in v.Tir.v_name bm e2

  (* [name] is captured (as a free variable) by a CLOSURE [v = EAlloc($Clo_…,
     [fn_ptr; …captures…])] that does NOT escape the current function — it is
     only invoked locally ([ECallPtr(v, …)]: join points minted by join_points,
     immediately-applied lambdas) or consumed by [__try_call*].  A non-escaping
     closure never transfers ownership of its captured FVs to a longer-lived
     value, so the capture is a borrowing dup (Perceus IncRC's the FV for the
     closure's owned ref — perceus.ml:425), NOT a transfer of the caller's
     reference.  Classify [name] by its remaining uses in [e2] only — do NOT let
     the EAlloc capture (the generic case below) mark it owned.  Without this, a
     resource captured by a shared match continuation or a transaction/property
     guard (`__try_call_val(fn _ -> cb(conn))`, `match d do … Db.query(conn,…) …`
     whose branches share a conn-capturing join point) is wrongly inferred :own,
     so the whole call chain frees it while the caller still holds and uses it —
     a use-after-free (Depot Transaction.run/tx_begin → Migration.run →
     Db.close(conn)). *)
  | Tir.ELet (v, Tir.EAlloc (ty, args), e2)
    when is_clo_struct_ty ty
         && List.exists (atom_is name) args
         && not (String.equal v.Tir.v_name name)
         && not (closure_escapes v.Tir.v_name e2) ->
    owned_in name bm e2

  | Tir.ELet (v, e1, e2) ->
    owned_in name bm e1
    || (not (String.equal v.Tir.v_name name) && owned_in name bm e2)

  | Tir.ELetRec (fns, body) ->
    owned_in name bm body
    || List.exists (fun fn ->
         let shadowed =
           List.exists (fun p -> String.equal p.Tir.v_name name) fn.Tir.fn_params
         in
         not shadowed && owned_in name bm fn.Tir.fn_body
       ) fns

  (* ── Pattern matching ─────────────────────────────────────────────────── *)
  | Tir.ECase (scrutinee, branches, default) ->
    (* FBIP-aware: if the scrutinee IS our variable and any branch allocates
       a constructor of the same base type, this is a "reconstruct" pattern
       (e.g. match t { Leaf(n) -> Leaf(n+1) }).  FBIP needs ownership of the
       scrutinee to reuse its memory, so treat this as an owning use. *)
    let fbip_owns =
      atom_is name scrutinee &&
      (match scrutinee with
       | Tir.AVar v ->
         (match v.Tir.v_ty with
          | Tir.TCon (base_type, _) ->
            List.exists (fun br ->
              has_matching_alloc base_type br.Tir.br_body
            ) branches
          | _ -> false)
       | _ -> false)
    in
    (* Field-escape: if the scrutinee IS our variable (and its type is a heap
       constructor) and any branch uses any [br_var] in an owning position in
       the body, the scrutinee itself is an owning use.
       Pattern-match extraction gives the field's value without incrementing
       its refcount — the RC stays on the parent.  If the field then escapes
       (returned, stored, passed to an owning position), the caller receives
       an aliased pointer without ownership: the parent still holds the same
       rc, so the next read of the parent would double-free or
       use-after-free the child (this is the "second read returns None" /
       local RC underflow class of bug).
       Note we intentionally do NOT gate on the [br_var]'s own [v_ty]:
       [Lower] creates [br_vars] with a placeholder [TVar "_"] type even
       when the concrete constructor field is heap-carrying (e.g.
       [List(String)] inside [Box(...)]) and [Rc_types.borrow_eligible]
       returns false for [TVar _].
       For the same reason we also do NOT gate on the scrutinee's own type:
       closure-generated helpers (e.g. the [go] accumulator loop inside
       [List.map]) have their parameters typed as [TVar "_"] by Lower even
       after monomorphisation, so [borrow_eligible scrutinee.v_ty] would also be
       false for them — causing field-escape to be missed entirely. Since
       ECase is only generated for variant/tuple types that are always
       heap-allocated in March, any [AVar] scrutinee is conservatively safe
       to treat as potentially RC-carrying.
       We follow through simple let-aliasing ([let v = x in ...] where [x] is
       the name we are tracking): such lets merely rename the alias without
       escaping it.  This avoids over-promotion for the common pattern
       [match conn do | Conn(s) -> println(s) end] which compiles to
       [case conn of Conn($f) -> let s = $f in println(s)] — [$f] is
       assigned to [s] but [s] is then only borrowed, so no escape
       actually occurs. *)
    (* Note: [escapes_through] only follows DIRECT aliasing (`let v = src
       in ...`).  An optimisation pass that introduces an indirect alias
       (e.g. `let v = identity(src) in ...` where [identity] returns its
       argument unchanged) would not be tracked here.  The fallback to
       [owned_in name bm e] keeps that case safe: [owned_in] treats the call
       as owning iff its borrow map says so, so the worst case is a
       parameter being conservatively marked owned (perf hit, not a
       correctness bug).  If a future pass starts producing such patterns,
       extend this matcher with an [EApp] case that recognises identity-like
       wrappers (e.g. via a hard-coded set, or by inspecting the callee's
       borrow modes + return shape). *)
    let rec escapes_through (name : string) (e : Tir.expr) : bool =
      match e with
      | Tir.ELet (v, Tir.EAtom (Tir.AVar src), body)
        when String.equal src.Tir.v_name name ->
        (* [let v = name in body]: the alias [v] carries [name]'s rc forward.
           Check whether [v] (or any further alias) escapes in [body]; also
           honour shadowing of [name]. *)
        escapes_through v.Tir.v_name body
        || (not (String.equal v.Tir.v_name name)
            && owned_in name bm body)
      | _ -> owned_in name bm e
    in
    let field_escape_owns =
      atom_is name scrutinee &&
      (match scrutinee with
       | Tir.AVar v ->
         (* TTuple and TRecord: Perceus's scrutinee_borrowed mechanism already
            handles field escapes correctly via ECase — when the scrutinee is
            in live_after (borrowed), br_vars are added to live_after and
            EIncRC is emitted for any extracted field used at a non-last
            position.  Marking tuple/record params as "owned" here causes
            borrow inference to flip them to cfg:own, which prevents
            scrutinee_borrowed from firing and lets Perceus emit EDecRC on
            the extracted field string without a matching EIncRC — RC
            underflow when the same tuple is passed to the function in a loop.
            ADT (TCon) scrutinees keep the existing field_escape_owns check
            because FBIP reuse and ADT-specific ownership patterns need it. *)
         (match v.Tir.v_ty with
          | Tir.TTuple _ | Tir.TRecord _ -> false
          (* A variant with no heap-carrying field anywhere: an extracted
             field is a scalar, so the aliasing hazard this rule guards
             against cannot arise.  See [_scalar_only]. *)
          | t when is_scalar_only_ty t -> false
          | _ -> true)
       | _ -> false) &&
      List.exists (fun br ->
        let n_fields = List.length br.Tir.br_vars in
        let scrut_ty = match scrutinee with
          | Tir.AVar v -> v.Tir.v_ty | _ -> Tir.TUnit in
        list_any_idx (fun i bv ->
          (* Per field: a binder whose field is provably a scalar cannot
             alias a heap child, whatever the rest of the type holds.  See
             [ctor_field_is_scalar]. *)
          not (ctor_field_is_scalar scrut_ty br.Tir.br_tag n_fields i)
          && escapes_through bv.Tir.v_name br.Tir.br_body
        ) br.Tir.br_vars
      ) branches
    in
    let third = List.exists (fun br ->
      let shadowed =
        List.exists (fun v -> String.equal v.Tir.v_name name) br.Tir.br_vars
      in
      not shadowed && owned_in name bm br.Tir.br_body
    ) branches in
    let fourth = Option.fold ~none:false ~some:(owned_in name bm) default in
    fbip_owns || field_escape_owns || third || fourth

  (* ── Sequencing ───────────────────────────────────────────────────────── *)
  | Tir.ESeq (e1, e2) ->
    owned_in name bm e1 || owned_in name bm e2

  (* ── Read-only / RC management ────────────────────────────────────────── *)
  (* EField is a struct field read — not a storing use. *)
  (* EReuse is FBIP cell reuse — not treated as owning for the source value. *)
  | Tir.EField _ | Tir.EReuse _ | Tir.EFree _
  | Tir.EIncRC _ | Tir.EDecRC _ | Tir.EAtomicIncRC _ | Tir.EAtomicDecRC _ ->
    false

  (* TRMC.  EAllocHole STORES its operands into a fresh cell, exactly like
     EAlloc — an owning use.  ESetField likewise moves the stored value into
     the object; the TARGET is only mutated, which is not an owning use of
     the target itself. *)
  | Tir.EAllocHole (_, _, args, _) ->
    List.exists (fun a -> atom_is name a) args
  | Tir.ESetField (_, _, v) -> atom_is name v

(* ── Fixpoint inference ───────────────────────────────────────────────────── *)

(* ── Loop-carried record parameters ────────────────────────────────────────

   A record parameter that is only read is borrowed ([Kind.borrowable_of]).
   One shape must stay OWNED even though every use of it is a read:

     fn loop(st, n) do
       if n == 0 do st.total else loop({ st with total: st.total + n }, n - 1) end
     end

   Borrowed, [st] is released by whoever called [loop] -- and for the record
   built on each iteration that caller is [loop] itself, after its tail call.
   [Llvm_tco] turns the tail call into a back-edge, where "after the call"
   does not exist: the release is pushed on the loop's pending-drop list and
   runs when the loop returns ([march_tco_defer_push]).  Nothing leaks, but
   the loop holds every iteration's record until it exits: memory linear in
   the iteration count, unbounded for a loop that never returns (an actor or
   game loop).  Owned, each iteration releases the record it was handed
   before jumping with the next, in constant space.  (Before the pending-drop
   list existed the release was discarded outright; that leak is why records
   were excluded from borrowing altogether from 5bedb1232 until this rule.)

   The rule: when a call from [f] to a function [g] in the same call-graph
   cycle -- [f] itself, or a mutual-recursion partner -- passes at a record
   parameter of [g] anything other than one of [f]'s own BORROWED parameters,
   that parameter of [g] is owned.  A borrowed parameter forwarded unchanged
   ([sum(c, i - 1, acc + c.n)]) needs no release anywhere, so it keeps the
   loop a loop and stays borrowed; that is the read-only-helper shape this
   exists to keep cheap.  Every call position is considered, not only tail
   calls: tail position is decided after Perceus has run, and
   over-approximating costs a retain/release pair, never correctness.

   Cycles are the strongly connected components of the direct-call graph.
   Calls through a closure are not edges; a loop through one is not flattened
   by [Llvm_tco] either. *)

(** Direct callees ([EApp]) of an expression, with their arguments, each
    paired with the names that are still the enclosing function's parameters
    at that point (a binder of the same name hides one). *)
let rec iter_calls (scope : (string, unit) Hashtbl.t)
    (k : Tir.var -> Tir.atom list -> unit) (e : Tir.expr) : unit =
  let under (names : string list) (body : Tir.expr) =
    let hidden = List.filter (Hashtbl.mem scope) names in
    List.iter (Hashtbl.remove scope) hidden;
    iter_calls scope k body;
    List.iter (fun n -> Hashtbl.replace scope n ()) hidden
  in
  match e with
  | Tir.EApp (f, args) -> k f args
  | Tir.ELet (v, e1, e2) ->
    iter_calls scope k e1; under [v.Tir.v_name] e2
  | Tir.ESeq (e1, e2) -> iter_calls scope k e1; iter_calls scope k e2
  | Tir.ECase (_, branches, default) ->
    List.iter (fun br ->
        under (List.map (fun v -> v.Tir.v_name) br.Tir.br_vars) br.Tir.br_body)
      branches;
    Option.iter (iter_calls scope k) default
  | Tir.ELetRec (fns, body) ->
    let names = List.map (fun fn -> fn.Tir.fn_name) fns in
    List.iter (fun fn ->
        under (names @ List.map (fun p -> p.Tir.v_name) fn.Tir.fn_params)
          fn.Tir.fn_body) fns;
    under names body
  | _ -> ()

(** The module's direct calls, read once per [infer_module]. *)
type call_graph = {
  comp : (string, int) Hashtbl.t;
    (** function name -> its strongly connected component (Tarjan).  A
        component is numbered after every component it calls, so ascending
        numbers visit callees before their callers. *)
  callees : (string, string list) Hashtbl.t;
    (** function name -> the module functions its body calls *)
}

let call_graph (fns : Tir.fn_def list) : call_graph =
  let defined = Hashtbl.create 256 in
  List.iter (fun fn -> Hashtbl.replace defined fn.Tir.fn_name fn) fns;
  let callees = Hashtbl.create 256 in
  let succs (fn : Tir.fn_def) : string list =
    let out = ref [] in
    let rec go = function
      | Tir.EApp (f, _) ->
        let g = f.Tir.v_name in
        if Hashtbl.mem defined g then out := g :: !out
      | Tir.ELet (_, a, b) | Tir.ESeq (a, b) -> go a; go b
      | Tir.ECase (_, brs, def) ->
        List.iter (fun br -> go br.Tir.br_body) brs; Option.iter go def
      | Tir.ELetRec (fns, body) ->
        List.iter (fun f -> go f.Tir.fn_body) fns; go body
      | _ -> ()
    in
    go fn.Tir.fn_body;
    Hashtbl.replace callees fn.Tir.fn_name !out;
    !out
  in
  let index = Hashtbl.create 256 and low = Hashtbl.create 256 in
  let on_stack = Hashtbl.create 256 and comp = Hashtbl.create 256 in
  let stack = ref [] and next = ref 0 and next_comp = ref 0 in
  (* Iterative: a module's call chains can be deeper than the OCaml stack
     is comfortable with. *)
  let visit (root : string) =
    let frames = ref [] in
    let enter n =
      Hashtbl.replace index n !next; Hashtbl.replace low n !next; incr next;
      stack := n :: !stack; Hashtbl.replace on_stack n ();
      frames := (n, ref (succs (Hashtbl.find defined n))) :: !frames
    in
    enter root;
    while !frames <> [] do
      let (n, rest) = List.hd !frames in
      match !rest with
      | m :: tl ->
        rest := tl;
        if not (Hashtbl.mem index m) then enter m
        else if Hashtbl.mem on_stack m then
          Hashtbl.replace low n (min (Hashtbl.find low n) (Hashtbl.find index m))
      | [] ->
        frames := List.tl !frames;
        (match !frames with
         | (parent, _) :: _ ->
           Hashtbl.replace low parent
             (min (Hashtbl.find low parent) (Hashtbl.find low n))
         | [] -> ());
        if Hashtbl.find low n = Hashtbl.find index n then begin
          let rec pop () =
            match !stack with
            | m :: tl ->
              stack := tl; Hashtbl.remove on_stack m;
              Hashtbl.replace comp m !next_comp;
              if not (String.equal m n) then pop ()
            | [] -> ()
          in
          pop (); incr next_comp
        end
    done
  in
  List.iter (fun fn ->
      if not (Hashtbl.mem index fn.Tir.fn_name) then visit fn.Tir.fn_name) fns;
  { comp; callees }

(** Like [iter_calls], for the loop-carried rule's non-record arm: [k] gets
    each direct call with the set of names bound, at that point, to a value
    the enclosing function does not own -- one of its BORROWED parameters
    ([derived] on entry), a field projected from one, or a variable a case
    over one binds -- so passing it on releases nothing in the caller. *)
let rec iter_calls_derived (derived : (string, unit) Hashtbl.t)
    (k : (string, unit) Hashtbl.t -> Tir.var -> Tir.atom list -> unit)
    (e : Tir.expr) : unit =
  let is_derived = function
    | Tir.AVar v -> Hashtbl.mem derived v.Tir.v_name
    | _ -> false in
  let under (bind : string list) (hide : string list) (body : Tir.expr) =
    let saved = List.map (fun n -> (n, Hashtbl.mem derived n)) (bind @ hide) in
    List.iter (Hashtbl.remove derived) hide;
    List.iter (fun n -> Hashtbl.replace derived n ()) bind;
    iter_calls_derived derived k body;
    List.iter (fun (n, was) ->
        if was then Hashtbl.replace derived n () else Hashtbl.remove derived n)
      saved
  in
  match e with
  | Tir.EApp (f, args) -> k derived f args
  | Tir.ELet (v, e1, e2) ->
    iter_calls_derived derived k e1;
    let from_derived = match e1 with
      | Tir.EField (a, _) | Tir.EAtom a -> is_derived a
      | _ -> false in
    if from_derived then under [v.Tir.v_name] [] e2
    else under [] [v.Tir.v_name] e2
  | Tir.ESeq (e1, e2) -> iter_calls_derived derived k e1; iter_calls_derived derived k e2
  | Tir.ECase (scrut, branches, default) ->
    let d = is_derived scrut in
    List.iter (fun br ->
        let vs = List.map (fun v -> v.Tir.v_name) br.Tir.br_vars in
        if d then under vs [] br.Tir.br_body else under [] vs br.Tir.br_body)
      branches;
    Option.iter (iter_calls_derived derived k) default
  | Tir.ELetRec (fns, body) ->
    let names = List.map (fun fn -> fn.Tir.fn_name) fns in
    List.iter (fun fn ->
        under [] (names @ List.map (fun p -> p.Tir.v_name) fn.Tir.fn_params)
          fn.Tir.fn_body) fns;
    under [] names body
  | _ -> ()

(** Escape hatch: [MARCH_NO_OWNED_LOOP_ARGS=1] turns off the non-record half
    of [loop_carried_flips] below (a parameter an in-cycle call hands an owned
    value), for A/B runs and for the fixture that pins the TCO deferred-release
    fallback (test/native/mutual_tco_deferred_drop.march), which this rule
    otherwise makes unreachable.  Read once per process; part of the CAS key
    (bin/main.ml). *)
let owned_loop_args_env_disabled : bool Lazy.t =
  lazy (match Sys.getenv_opt "MARCH_NO_OWNED_LOOP_ARGS" with
      | Some ("1" | "true" | "yes") -> true
      | _ -> false)

(** The (function, parameter index) pairs the loop-carried rule makes owned
    under the current map [bm] -- see the section comment.  Only positions
    still borrowed are reported, so an empty answer means no change.  [fns]
    may leave out a function that calls nothing in its own cycle: the rule
    says nothing about it. *)
let loop_carried_flips (k_table : Kind.table) (sccs : (string, int) Hashtbl.t)
    (by_name : (string, Tir.fn_def) Hashtbl.t)
    (fns : Tir.fn_def list) (bm : borrow_map) : (string * int) list =
  let is_record ty =
    match Kind.canonical_ty k_table ty with Tir.TRecord _ -> true | _ -> false in
  let flips = ref [] in
  List.iter (fun (f : Tir.fn_def) ->
      match Hashtbl.find_opt sccs f.Tir.fn_name with
      | None -> ()
      | Some cf ->
        let scope = Hashtbl.create 8 in
        List.iteri (fun j p ->
            if is_borrowed bm f.Tir.fn_name j then
              Hashtbl.replace scope p.Tir.v_name ())
          f.Tir.fn_params;
        iter_calls scope (fun g args ->
            match Hashtbl.find_opt sccs g.Tir.v_name,
                  Hashtbl.find_opt by_name g.Tir.v_name with
            | Some cg, Some gdef when cg = cf ->
              List.iteri (fun i a ->
                  match List.nth_opt gdef.Tir.fn_params i with
                  | Some p when is_record p.Tir.v_ty
                                && is_borrowed bm g.Tir.v_name i ->
                    let forwarded = match a with
                      | Tir.AVar v -> Hashtbl.mem scope v.Tir.v_name
                      | _ -> false in
                    if not forwarded then
                      flips := (g.Tir.v_name, i) :: !flips
                  | _ -> ())
                args
            | _ -> ())
          f.Tir.fn_body;
        (* Any other borrowable parameter (a native array, a list, a
           string...): owned when a call in the cycle passes it a value [f]
           OWNS -- a call's result, or a field of one.  Borrowed, [f] must
           release that value after the call returns, so a self tail call is
           no longer in tail position and every frame keeps its value alive
           until the recursion unwinds
           (specs/progress/2026-12-01-borrowed-projection-defeats-tail-call.md).
           A value derived from [f]'s own borrowed parameters (a list walk's
           tail) needs no release and keeps the parameter borrowed; so does
           a literal. *)
        if not (Lazy.force owned_loop_args_env_disabled) then
        let derived = Hashtbl.copy scope in
        iter_calls_derived derived (fun derived g args ->
            match Hashtbl.find_opt sccs g.Tir.v_name,
                  Hashtbl.find_opt by_name g.Tir.v_name with
            | Some cg, Some gdef when cg = cf ->
              (* A TRMC destination-passing helper's last argument is the
                 parent cell it writes through, never consumed
                 ([Perceus_core.dps_consumed_args]): not a value to own. *)
              let n_args = List.length args in
              let dps =
                let m = "$dps" and name = g.Tir.v_name in
                let rec go i =
                  i + String.length m <= String.length name
                  && (String.sub name i (String.length m) = m || go (i + 1)) in
                go 0 in
              let is_dps_dest i = dps && i = n_args - 1 in
              List.iteri (fun i a ->
                  if is_dps_dest i then () else
                  match List.nth_opt gdef.Tir.fn_params i, a with
                  | Some p, Tir.AVar v when not (is_record p.Tir.v_ty)
                                            && is_borrowed bm g.Tir.v_name i
                                            && not (Hashtbl.mem derived v.Tir.v_name) ->
                    flips := (g.Tir.v_name, i) :: !flips
                  | _ -> ())
                args
            | _ -> ())
          f.Tir.fn_body)
    fns;
  !flips


(** Infer the borrow map for all functions in [m].

    Algorithm:
    1. Initialise all RC-needing parameters as borrowed (optimistic).
    2. For each function, for each currently-borrowed parameter, check whether
       any owning use exists in the function body using the current borrow_map.
       If so, flip the parameter to owned.
    3. Repeat until the map reaches a fixpoint (no more flips occur).

    The order functions are visited in cannot change the answer: a rule only
    ever asks whether a parameter is NOT borrowed any more ([owned_in]'s call
    case, [loop_carried_flips]' scope), so a flip can enable other flips and
    never prevent one, and every order ends in the same map.  It decides how
    many rounds that takes.  Callees come first ([call_graph]), so outside a
    call cycle a function is judged against final answers and the first
    round settles nearly everything; in the module's own order a flip climbed
    about one caller a round (9 full rounds on forgepm).

    The rounds between the first and the last look only at functions with a
    callee whose modes changed.  That is a shortcut and is not trusted: the
    inference ends only when a round over EVERY function changes nothing, so
    a revisit the shortcut missed costs a round and not a wrong mode, which
    would be a use-after-free.

    Termination: parameters only transition borrowed → owned, never back.
    The iteration is bounded by the total number of RC-needing parameters.

    Params whose types are not [Rc_types.borrow_eligible] are left as
    [false] (owned / not relevant); the RC pass will not attempt to
    increment/decrement them regardless. *)
let _borrow_debug : bool Lazy.t =
  lazy (Sys.getenv_opt "MARCH_DEBUG_BORROW" <> None)

let print_borrow_map (m : Tir.tir_module) (bm : borrow_map) =
  Printf.eprintf "[borrow] %s\n" m.Tir.tm_name;
  List.iter (fun fn ->
    match StringMap.find_opt fn.Tir.fn_name bm with
    | None -> ()
    | Some modes ->
      let n = Array.length modes in
      if n = 0 then ()
      else begin
        let param_names = List.map (fun p -> p.Tir.v_name) fn.Tir.fn_params in
        let pairs = List.mapi (fun i p ->
          let borrowed = i < n && modes.(i) in
          if borrowed then Printf.sprintf "%s:borrow" p
          else Printf.sprintf "%s:own" p
        ) param_names in
        Printf.eprintf "  %s(%s)\n" fn.Tir.fn_name (String.concat ", " pairs)
      end
  ) m.Tir.tm_fns;
  Printf.eprintf "%!"

let infer_module ?(k_table : Kind.table option) (m : Tir.tir_module) : borrow_map =
  let k_table = match k_table with Some t -> t | None -> Kind.of_module m in
  (* Per-module: which variant types carry no heap field anywhere.  Consulted
     by [field_escape_owns] — see [_scalar_only]. *)
  set_scalar_only_types m.Tir.tm_types;
  set_variant_decls m.Tir.tm_types;
  (* Initialise: borrow-eligible params start as borrowed; others are false. *)
  let init =
    List.fold_left (fun acc fn ->
      let n = List.length fn.Tir.fn_params in
      let free = lazy (Dce.free_vars fn.Tir.fn_body) in
      let modes = Array.init n (fun i ->
        (* Param 0 of an apply function is [$clo], and it is OWNED by the
           callee per the closure-apply ABI — pinned here rather than left to
           the fixpoint, which cannot discover it: an apply function's only
           use of $clo is [EField] extraction of captured variables, and
           [owned_in]'s EField case is defined as non-owning, so $clo would
           stay borrow-classified forever.

           This pin is what makes [Perceus.insert_apply_fn_clo_drop] sound.
           There are TWO independent notions of "$clo is borrowed" and they
           must agree: this map (what CALLERS consult in Perceus's [EApp]
           case) and the per-function [borrowed] set (what suppresses the
           callee's own drop).  Flipping only the latter makes the caller
           filter $clo out of [non_borrowed_args] — emitting NO [EIncRC] even
           when the closure is live after the call — while the callee starts
           decrementing, so the callee releases the caller's only reference.
           A prior attempt did exactly that and produced 3 double-frees plus 8
           stdlib crashes.  With this pin [find_inc_vars] increments a
           live-after closure and transfers the reference when it is not.

           It must live in [init], NOT in the post-fixpoint extern seeding
           below: [owned_in] consults [is_borrowed] during iteration, so a
           late seed would leave callers-of-callers classified against the
           stale answer.

           The same pin covers every USER parameter of an apply function, for
           the same reason from the other side: every caller of a closure
           transfers a reference to each argument (Perceus's [ECallPtr] case,
           the C runtime's higher-order helpers), so a callee that left a
           read-only parameter borrowed never released it — one leaked
           argument per call, and an immortal one when the caller kept it.
           An owned parameter the body never uses is released at entry by
           [Perceus.insert_dead_apply_param_drops].  See [Clo_flags] for the
           whole convention. *)
        if Tir_names.is_apply_fn fn.Tir.fn_name then false
        (* The hot-reload live-data check ([Tir_names.migrate_check_suffix])
           is called by the C reload server, which hands it one reference to
           a copy of the live state; owned, so the check releases it. *)
        else if Tir_names.is_migrate_check_name fn.Tir.fn_name then false
        (* An actor's dispatch fn ([Name_dispatch($actor, $msg)]) is called
           only by the C runtime's actor loop ([actor_green_thread]), which
           TRANSFERS its reference to the message: it frees a message itself
           only when the actor is already dead, never after a dispatch. Left
           to the fixpoint, $msg stays borrowed (the body only scrutinises it
           and extracts fields), so nobody released it and every message a
           compiled actor received leaked, shell and heap fields alike
           (specs/progress/2026-10-01-compiled-actor-and-nominal-record-leaks.md). Pinned
           owned here, in [init], for the same reason as the apply-fn pin:
           callers must consult the final answer during iteration. $actor
           (param 0) stays borrowed: the runtime keeps the actor record. The
           [$msg] name check keeps a user fn that merely ends in "_dispatch"
           out of the pin; user code cannot spell a [$]-prefixed name. *)
        else if i = 1
             && Tir_names.is_actor_dispatch_fn fn.Tir.fn_name
             && String.equal (List.nth fn.Tir.fn_params i).Tir.v_name "$msg"
        then false
        (* A parameter the body never mentions is borrowed, whatever its
           type: the callee neither reads nor releases it, so the caller
           keeps its reference and releases it as for any borrowed argument.
           [Kind.borrowable_of] says owned for a closure ([TFn]) or an erased
           ([TVar]) parameter, and outside an apply fn nothing drops an owned
           parameter that has no use to hang the release on
           ([Perceus.insert_dead_apply_param_drops] is apply-fn only), so a
           direct call leaked the argument once per call
           (specs/progress/2026-10-12-unused-owned-closure-param-leak.md).
           The fixpoint never flips it back: with no use there is no owning
           use.  [Clo_flags] reads this map, so a [$clo_wrap] trampoline
           releases the argument after forwarding, as before. *)
        else if not (Dce.StringSet.mem (List.nth fn.Tir.fn_params i).Tir.v_name
                       (Lazy.force free)) then true
        else Kind.borrowable_of k_table (List.nth fn.Tir.fn_params i).Tir.v_ty
      ) in
      StringMap.add fn.Tir.fn_name modes acc
    ) StringMap.empty m.Tir.tm_fns
  in
  let { comp = sccs; callees } = call_graph m.Tir.tm_fns in
  let comp_of fn = Hashtbl.find sccs fn.Tir.fn_name in
  let ordered =
    List.stable_sort (fun a b -> Int.compare (comp_of a) (comp_of b)) m.Tir.tm_fns in
  let callees_of fn =
    Option.value ~default:[] (Hashtbl.find_opt callees fn.Tir.fn_name) in
  let by_name = Hashtbl.create 256 in
  List.iter (fun fn -> Hashtbl.replace by_name fn.Tir.fn_name fn) m.Tir.tm_fns;
  (* The functions the loop-carried rule can say anything about. *)
  let in_cycle =
    List.filter (fun fn ->
        List.exists (fun g -> Hashtbl.find sccs g = comp_of fn) (callees_of fn))
      m.Tir.tm_fns in
  (* Fixpoint loop.  [stale]: the functions whose modes the last round
     changed, or [None] to visit every function. *)
  let rec iterate (stale : (string, unit) Hashtbl.t option) (bm : borrow_map)
    : borrow_map =
    let flipped = Hashtbl.create 64 in
    let needs_visit fn = match stale with
      | None -> true
      | Some names ->
        List.exists (fun g -> Hashtbl.mem names g || Hashtbl.mem flipped g)
          (callees_of fn) in
    let bm' =
      List.fold_left (fun acc fn ->
        let name = fn.Tir.fn_name in
        match StringMap.find_opt name acc with
        | Some modes when Array.exists Fun.id modes && needs_visit fn ->
          (* For each parameter still borrowed, look for an owning use. *)
          let flips =
            List.mapi (fun i p ->
                i < Array.length modes && modes.(i)
                && owned_in p.Tir.v_name acc fn.Tir.fn_body) fn.Tir.fn_params in
          if not (List.mem true flips) then acc
          else begin
            Hashtbl.replace flipped name ();
            let modes = Array.copy modes in
            List.iteri (fun i flip -> if flip then modes.(i) <- false) flips;
            StringMap.add name modes acc
          end
        | _ -> acc
      ) bm ordered
    in
    (* Loop-carried record parameters are owned -- see [loop_carried_flips]. *)
    let bm' =
      List.fold_left (fun acc (g, i) ->
          match StringMap.find_opt g acc with
          | Some modes when i < Array.length modes && modes.(i) ->
            let modes = Array.copy modes in
            modes.(i) <- false;
            Hashtbl.replace flipped g ();
            StringMap.add g modes acc
          | _ -> acc)
        bm' (loop_carried_flips k_table sccs by_name in_cycle bm')
    in
    if Hashtbl.length flipped > 0 then iterate (Some flipped) bm'
    else if stale <> None then iterate None bm'
    else bm'
  in
  let result = iterate None init in
  (* Seed user-defined extern (FFI) functions: their heap arguments are
     borrowed by default (Phase 2 FFI ownership convention), so Perceus drops
     them caller-side after the call.  Without this seeding they fall through to
     the empty hardcoded [extern_borrow_table] → owned → the caller never frees
     the arg and a borrow-style binding leaks. *)
  let result =
    List.fold_left (fun acc (ed : Tir.extern_decl) ->
      (* A heap param is borrowed by default (caller frees after the call),
         EXCEPT when declared `consume`: ownership transfers to the binding,
         so it is NOT borrowed and Perceus does not emit a caller-side drop. *)
      let modes = Array.of_list (List.mapi (fun i pty ->
        let consumed = match List.nth_opt ed.Tir.ed_consumed i with
          | Some c -> c | None -> false in
        Kind.borrowable_of k_table pty && not consumed
      ) ed.Tir.ed_params) in
      StringMap.add ed.Tir.ed_march_name modes acc
    ) result m.Tir.tm_externs
  in
  if Lazy.force _borrow_debug then print_borrow_map m result;
  result
