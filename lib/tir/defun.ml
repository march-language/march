(** Defunctionalization pass for the March TIR.

    Eliminates lambdas (ELetRec-as-value) by:
    1. Computing free variables of each lambda
    2. Creating TDClosure structs for each lambda's captured environment
    3. Lifting lambda bodies to top-level functions with free vars as leading params
    4. Replacing lambda creation sites with EAlloc of the closure struct
    5. Replacing indirect calls (EApp of TFn-typed non-top-level vars) with ECallPtr *)

module StringSet = Set.Make(String)

(** Names that are globally known and should never be treated as free
    variables: built-in operators, primitives, and list helpers. *)
let builtin_names : StringSet.t =
  List.fold_left (fun s n -> StringSet.add n s) StringSet.empty
    [ "+"; "-"; "*"; "/"; "%"; "negate";
      "+."; "-."; "*."; "/.";
      "<"; ">"; "<="; ">="; "&&"; "||";
      "=="; "!="; "++";
      "print"; "println"; "print_line"; "print_stderr"; "print_int"; "print_float";
      "int_to_string"; "float_to_string"; "bool_to_string"; "atom_to_string";
      "string_to_int"; "string_length"; "string_concat";
      "string_byte_length"; "string_byte_at"; "string_is_empty";
      "string_join"; "string_concat3"; "string_concat_n";
      "read_line"; "io_read_line"; "io_read_line_opt"; "read_byte"; "io_read_byte"; "not";
      "panic";
      "head"; "tail"; "is_nil";
      "to_string"; "kill"; "is_alive";
      "actor_stop"; "actor_is_draining"; "actor_pid_indices";
      "send"; "spawn"; "actor_get_int";
      "task_spawn"; "task_await"; "task_await_unwrap"; "task_poll";
      "task_yield"; "task_spawn_steal"; "task_reductions";
      (* Cancellation/race builtins — each has a dedicated codegen arm in
         llvm_emit (task_cancel_by_id/task_cancel/task_is_cancelled/
         task_cancel_token_new/task_spawn_with_cancel).  Without a builtin_names
         entry, defun treats a reference to one (e.g. `List.each(rest, fn t ->
         task_cancel_by_id(t))` in Task.race/any) as a first-class function and
         emits a `@task_cancel_by_id$clo_wrap` trampoline whose body calls the
         non-existent `@task_cancel_by_id` (only the C symbol
         `@march_task_cancel_by_id` exists) → `use of undefined value`. *)
      "task_cancel_by_id"; "task_cancel"; "task_is_cancelled";
      "task_cancel_token_new"; "task_spawn_with_cancel";
      "get_work_pool";
      (* Signal.watch builtins — keep as EApp for dedicated codegen *)
      "signal_watch"; "signal_unwatch"; "signal_raise_self";
      (* Float builtins *)
      "float_abs"; "float_ceil"; "float_floor"; "float_round";
      "float_truncate"; "int_to_float";
      (* Math builtins *)
      "math_sin"; "math_cos"; "math_tan";
      "math_asin"; "math_acos"; "math_atan"; "math_atan2";
      "math_sinh"; "math_cosh"; "math_tanh";
      "math_sqrt"; "math_cbrt";
      "math_exp"; "math_exp2";
      "math_log"; "math_log2"; "math_log10"; "math_pow";
      (* Extended string builtins *)
      "string_contains"; "string_starts_with"; "string_ends_with";
      "string_slice"; "string_split"; "string_split_first";
      "string_replace"; "string_replace_all";
      "string_to_lowercase"; "string_to_uppercase";
      "string_trim"; "string_trim_start"; "string_trim_end";
      "string_repeat"; "string_reverse"; "json_quote_string"; "json_parse_fast";
      "json_encode_value"; "json_number_string";
      "string_pad_left"; "string_pad_right";
      "string_grapheme_count"; "string_index_of"; "string_index_of_from";
      "string_last_index_of";
      "string_to_float";
      (* List builtins *)
      "list_append"; "list_concat"; "list_stable_sort_by"; "list_sort_by_int_key";
      (* File/Dir builtins *)
      "file_exists"; "dir_exists";
      "file_open"; "file_close"; "file_read"; "file_read_line"; "file_read_chunk";
      "file_open_write"; "file_write_handle"; "file_seek"; "file_flush";
      "dir_open"; "dir_open_write"; "file_open_at"; "dir_list_at";
      "file_write"; "file_append"; "file_append_sync"; "file_delete"; "file_copy"; "file_rename"; "file_stat";
      "file_symlink"; "file_read_link"; "file_real_path";
      "file_create_dir"; "file_create_dir_all";
      "dir_mkdir"; "dir_mkdir_p"; "dir_rmdir"; "dir_rm_rf"; "dir_list";
      "process_argv";
      "process_env"; "process_set_env"; "process_cwd"; "process_exit";
      "process_pid"; "process_spawn_sync"; "process_spawn_inherit"; "process_spawn_lines";
      "process_spawn_async"; "process_read_line"; "process_write"; "process_kill_proc"; "process_wait_proc";
      (* TCP/network builtins *)
      "tcp_connect"; "tcp_connect_timeout"; "tcp_close"; "tcp_shutdown"; "sleep_ms"; "tcp_listen"; "tcp_accept"; "tcp_accept_timeout"; "tcp_local_port";
      "udp_open"; "udp_resolve"; "udp_addr_to_string"; "udp_connect"; "udp_close"; "udp_local_addr"; "udp_stats"; "udp_send_batch"; "udp_send_many"; "udp_recv_batch";
      "quic_listen"; "quic_connect"; "quic_accept"; "quic_local_port"; "quic_close_endpoint"; "quic_open"; "quic_accept_stream"; "quic_conn_info"; "quic_stats"; "quic_close"; "quic_write"; "quic_finish"; "quic_reset"; "quic_read"; "quic_stop";
      "tcp_send_all"; "tcp_recv_all"; "tcp_recv_exact"; "tcp_recv_http"; "tcp_recv_http_headers";
      "tcp_recv_chunk"; "tcp_recv_chunked_frame";
      "tcp_recv_chunk_timeout"; "tcp_set_recv_timeout"; "tcp_recv_timeout";
      (* HTTP builtins *)
      "http_parse_request"; "http_serialize_response"; "http_server_listen";
      "http_serialize_request"; "http_parse_response";
      (* WebSocket builtins *)
      "ws_handshake"; "ws_recv"; "ws_send"; "ws_send_queued"; "ws_abort"; "ws_select";
      (* CSV builtins *)
      "csv_open"; "csv_next_row"; "csv_close";
      (* Resource ownership *)
      "own";
      (* Capability builtins *)
      "mint_cap"; "cap_impl"; "cap_dict";
     
      (* Monitor/supervision builtins *)
      "demonitor"; "monitor"; "dist_monitor_register"; "actor_terminal_reason"; "dist_monitor_pending"; "dist_monitor_ack"; "dist_monitor_forget_node"; "mailbox_size"; "mailbox_backlog"; "sched_stat"; "observe_query"; "observe_count_send"; "actor_inspect"; "actor_inspect_store"; "register_actor_inspect"; "actor_set_mailbox_limit";
      "run_until_idle"; "register_resource"; "get_cap";
      (* Named registry (Task 4) *)
      "actor_register"; "actor_unregister"; "actor_whereis"; "actor_registered";
      "epoch_hold"; "epoch_release"; "epoch_draining"; "epoch_drain"; "epoch_hold_next_spawn"; "epoch_holds"; "reload_request";
      "delivery_origin_set"; "delivery_origin_clear"; "delivery_failed_watch";
      "send_checked"; "revoke_cap"; "is_cap_valid";
      "pid_of_int"; "pid_to_int"; "get_actor_field";
      (* Handle-box primitives (ocap phase 2): direct calls, so the borrow
         table applies (an indirect call would own every argument). *)
      "handle_new"; "handle_enter"; "handle_leave"; "handle_close";
      "handle_detach"; "handle_is_closed"; "handle_aux";
      (* The supervise-block spawn glue's registration calls (lower_actor.ml).
         Their TFn-typed vars used to fall into the indirect-call rewrite, and
         an ECallPtr never consults Borrow's extern table, so Perceus dup'd
         the supervisor pid into register_supervisor and handed the child pid
         to register_supervisor_child as owned: two leaked references per
         supervisor and one per child
         (specs/progress/2026-09-24-pid-to-int-leak.md). *)
      "register_supervisor"; "register_supervisor_child";
      (* Comparison builtins used by derived Ord instances *)
      "march_compare_int"; "march_compare_float"; "march_compare_string";
      (* Hash builtins used by derived Hash instances *)
      "march_hash_int"; "march_hash_float"; "march_hash_string"; "march_hash_bool"; "march_hash_atom";
      (* Type-erased formatter — Show$String.show's body (lib/tir/lower.ml).
         Without this entry Defun treats the call as a closure application and
         emits `march_value_to_string._0(march_value_to_string, x)`, which on the
         JS backend is a reference to a symbol that does not exist. *)
      "march_value_to_string";
      (* Bitwise integer builtins *)
      "int_and"; "int_or"; "int_xor"; "int_not"; "int_shl"; "int_shr"; "int_popcount";
      (* IOList builtins *)
      "iolist_hash_fnv1a";
      (* HTTP server spawn/wait builtins *)
      "http_server_spawn_n"; "http_server_wait"; "http_server_bind_host";
      "http_server_tls_configure"; "http_server_set_timeouts"; "http_server_reload_tls";
      "http_server_set_max_request"; "http_server_set_main_protocols"; "http_server_set_http3";
      "http_server_plain_listener"; "http_server_add_listener"; "http_conn_is_tls"; "http_conn_version"; "http_conn_peer"; "http_send_early_hints";
      (* Char/byte conversion builtins *)
      "byte_to_char"; "char_is_alphanumeric"; "char_is_whitespace";
      (* Char builtins *)
      "char_from_int"; "char_to_int"; "char_is_alpha"; "char_is_digit";
      "char_is_lowercase"; "char_is_uppercase"; "char_to_lowercase"; "char_to_uppercase";
      (* Logger builtins *)
      "logger_set_level"; "logger_get_level"; "logger_add_context";
      "logger_clear_context"; "logger_get_context"; "logger_write";
      (* Logger v2, http_fetch and the try-call pair: explicit codegen rows
         since 2026-09-26.  Missing here, a call from a local fn became a
         `logger_add_field$clo_wrap` closure whose body called the C symbol
         with no declare ("use of undefined value", so Logger.with_fields and
         Logger.with_scope did not compile). *)
      "logger_add_field"; "logger_field_count"; "logger_get_fields";
      "logger_pop_to_depth"; "logger_dispatch"; "logger_register_appender";
      "logger_remove_appender"; "logger_clear_appenders";
      "logger_appender_names"; "logger_set_module_level";
      "logger_clear_module_level"; "logger_module_level";
      (* Diagnostics crash observers *)
      "diag_observe"; "diag_unobserve"; "diag_context_get"; "diag_context_set";
      "__panic_site"; "__assert_fail"; "__test_header";
      "http_fetch"; "http_fetch_available";
      "__try_call"; "__try_call_val";
      (* Integer builtins *)
      "int_abs"; "int_pow"; "int_max_value"; "int_min_value";
      "int_wrapping_add"; "int_wrapping_sub"; "int_wrapping_mul";
      "int_div"; "int_mod"; "int_div_euclid"; "int_mod_euclid";
      "int_div_floor"; "int_mod_floor";
      (* Float builtins *)
      "float_to_int"; "float_from_string"; "float_is_nan"; "float_is_infinite";
      "float_infinity"; "float_neg_infinity"; "float_nan"; "float_epsilon";
      (* TLS builtins *)
      "tls_connect"; "tls_accept"; "tls_close"; "tls_read"; "tls_read_timeout"; "tls_write";
      "tls_client_ctx"; "tls_server_ctx"; "tls_ctx_free";
      "tls_negotiated_alpn"; "tls_peer_cn";
      "tls_ctx_set_groups"; "tls_negotiated_group"; "tls_pq_available";
      (* Actor builtins *)
      "actor_call"; "actor_call_untyped"; "actor_cast"; "actor_reply"; "actor_reply_untyped"; "actor_abandon"; "actor_reply_retain"; "self"; "receive";
      (* actor_send_after/actor_cancel_timer (specs/progress/2026-08-12-
         language-level-timers.md) *)
      "actor_send_after"; "actor_cancel_timer";
      (* String conversion builtins *)
      "string_chars"; "string_from_chars";
      "string_to_codepoints"; "string_from_codepoint";
      (* Unix/time builtins *)
      "unix_time"; "unix_time_ms";
      (* ocap phase 1 capability check point *)
      "cap_check_raw";
      "gpu_dispatch_check_raw"; "gpu_readback_check_raw";
      (* ocap phase 4 authority slot *)
      "cap_layers"; "cap_set_launch"; "cap_save"; "cap_restore"; "cap_push";
      "cap_enter"; "cap_grant_text"; "cap_cwd"; "cap_realpath"; "cap_launch_fail";
      "mock_register"; "mock_lookup";
      "cap_rt_parse"; "cap_rt_admits"; "cap_rt_subset"; "cap_rt_frame_layer";
      "cap_rt_launch_init"; "cap_rt_check_layers"; "cap_rt_check_slow";
      (* Process self-inspection builtins *)
      "peak_rss_bytes"; "live_allocs";
      (* Comparison / hash builtins *)
      "compare"; "compare_int"; "compare_float"; "compare_string";
      (* Record builtins *)
      "record_get"; "record_put"; "record_has_key"; "record_keys";
      "record_values"; "record_entries"; "record_from_list";
      (* JSON builtins *)
      "to_json"; "from_json";
      (* HTML builtins *)
      "html_auto_escape";
      "html_escape_ctx";
      "html_hole";
      "html_render";
      "hb_new"; "hb_render"; "hb_finish";
      "iolist_to_string";
      (* Show builtins *)
      "show"; "to_string";
      (* Native array builtins *)
      "native_int_arr_make"; "native_int_arr_get"; "native_int_arr_set";
      "native_int_arr_length"; "native_int_arr_from_list"; "native_int_arr_to_list";
      "native_int_arr_map"; "native_int_arr_map2"; "native_int_arr_to_float_arr";
      "native_int_arr_fold"; "native_int_arr_sum"; "native_int_arr_sort";
      "native_int_arr_min"; "native_int_arr_max"; "native_int_arr_sumsq_dev";
      "native_float_arr_make"; "native_float_arr_get"; "native_float_arr_set";
      "native_float_arr_length"; "native_float_arr_from_list"; "native_float_arr_to_list";
      "native_float_arr_map"; "native_float_arr_map2"; "native_float_arr_fold"; "native_float_arr_sum";
      "native_float_arr_sort";
      "native_float_arr_min"; "native_float_arr_max"; "native_float_arr_sumsq_dev";
      (* DataFrame.filter's column filters. Missing until 2026-10-06, so every
         call went through call_ptr, where no borrow entry applies: the column
         array was handed over and never released. *)
      "native_int_arr_filter_mask"; "native_float_arr_filter_mask";
      (* Narrow-width native array builtins — f32/i32/u8 (P10 narrow types) *)
      "native_f32_arr_make"; "native_f32_arr_get"; "native_f32_arr_set";
      "native_f32_arr_length"; "native_f32_arr_from_list"; "native_f32_arr_to_list";
      "native_f32_arr_map"; "native_f32_arr_map2"; "native_f32_arr_sum"; "native_f32_arr_fold";
      "native_f32_arr_sort";
      "native_i32_arr_make"; "native_i32_arr_get"; "native_i32_arr_set";
      "native_i32_arr_length"; "native_i32_arr_from_list"; "native_i32_arr_to_list";
      "native_i32_arr_map"; "native_i32_arr_map2"; "native_i32_arr_sum"; "native_i32_arr_fold";
      "native_i32_arr_sort";
      "native_u8_arr_make"; "native_u8_arr_get"; "native_u8_arr_set";
      "native_u8_arr_length"; "native_u8_arr_from_list"; "native_u8_arr_to_list";
      "native_u8_arr_map"; "native_u8_arr_map2"; "native_u8_arr_sum"; "native_u8_arr_fold";
      "native_u8_arr_sort";
      "native_float_to_f32_arr"; "native_f32_to_float_arr";
      "native_int_to_i32_arr"; "native_i32_to_int_arr";
      "native_int_to_u8_arr"; "native_u8_to_int_arr";
      "native_i32_to_f32_arr"; "native_u8_to_f32_arr";
      (* Simd builtins — explicit 128-bit SIMD vector types
         (F32x4/F64x2/I32x4/I64x2/U8x16). 127 names per the op grid in
         docs/superpowers/plans/2026-08-10-simd-vector-types.md. *)
      (* f32x4 *)
      "simd_f32x4_splat"; "simd_f32x4_make"; "simd_f32x4_extract";
      "simd_f32x4_replace"; "simd_f32x4_load"; "simd_f32x4_store";
      "simd_f32x4_eq"; "simd_f32x4_lt"; "simd_f32x4_gt";
      "simd_f32x4_and"; "simd_f32x4_or"; "simd_f32x4_xor";
      "simd_f32x4_not"; "simd_f32x4_select"; "simd_f32x4_any";
      "simd_f32x4_all"; "simd_f32x4_first_set"; "simd_f32x4_add";
      "simd_f32x4_sub"; "simd_f32x4_mul"; "simd_f32x4_div";
      "simd_f32x4_min"; "simd_f32x4_max"; "simd_f32x4_fma";
      "simd_f32x4_sqrt"; "simd_f32x4_sum"; "simd_f32x4_hmin";
      "simd_f32x4_hmax";
      (* f64x2 *)
      "simd_f64x2_splat"; "simd_f64x2_make"; "simd_f64x2_extract";
      "simd_f64x2_replace"; "simd_f64x2_load"; "simd_f64x2_store";
      "simd_f64x2_eq"; "simd_f64x2_lt"; "simd_f64x2_gt";
      "simd_f64x2_and"; "simd_f64x2_or"; "simd_f64x2_xor";
      "simd_f64x2_not"; "simd_f64x2_select"; "simd_f64x2_any";
      "simd_f64x2_all"; "simd_f64x2_first_set"; "simd_f64x2_add";
      "simd_f64x2_sub"; "simd_f64x2_mul"; "simd_f64x2_div";
      "simd_f64x2_min"; "simd_f64x2_max"; "simd_f64x2_fma";
      "simd_f64x2_sqrt"; "simd_f64x2_sum"; "simd_f64x2_hmin";
      "simd_f64x2_hmax";
      (* i32x4 *)
      "simd_i32x4_splat"; "simd_i32x4_make"; "simd_i32x4_extract";
      "simd_i32x4_replace"; "simd_i32x4_load"; "simd_i32x4_store";
      "simd_i32x4_eq"; "simd_i32x4_lt"; "simd_i32x4_gt";
      "simd_i32x4_and"; "simd_i32x4_or"; "simd_i32x4_xor";
      "simd_i32x4_not"; "simd_i32x4_select"; "simd_i32x4_any";
      "simd_i32x4_all"; "simd_i32x4_first_set"; "simd_i32x4_add";
      "simd_i32x4_sub"; "simd_i32x4_mul"; "simd_i32x4_min";
      "simd_i32x4_max"; "simd_i32x4_shl"; "simd_i32x4_shr";
      "simd_i32x4_sum"; "simd_i32x4_hmin"; "simd_i32x4_hmax";
      (* i64x2 *)
      "simd_i64x2_splat"; "simd_i64x2_make"; "simd_i64x2_extract";
      "simd_i64x2_replace"; "simd_i64x2_load"; "simd_i64x2_store";
      "simd_i64x2_eq"; "simd_i64x2_lt"; "simd_i64x2_gt";
      "simd_i64x2_and"; "simd_i64x2_or"; "simd_i64x2_xor";
      "simd_i64x2_not"; "simd_i64x2_select"; "simd_i64x2_any";
      "simd_i64x2_all"; "simd_i64x2_first_set"; "simd_i64x2_add";
      "simd_i64x2_sub"; "simd_i64x2_mul"; "simd_i64x2_min";
      "simd_i64x2_max"; "simd_i64x2_shl"; "simd_i64x2_shr";
      "simd_i64x2_sum"; "simd_i64x2_hmin"; "simd_i64x2_hmax";
      (* u8x16 *)
      "simd_u8x16_splat"; "simd_u8x16_make"; "simd_u8x16_extract";
      "simd_u8x16_replace"; "simd_u8x16_load"; "simd_u8x16_store";
      "simd_u8x16_eq"; "simd_u8x16_lt"; "simd_u8x16_gt";
      "simd_u8x16_and"; "simd_u8x16_or"; "simd_u8x16_xor";
      "simd_u8x16_not"; "simd_u8x16_select"; "simd_u8x16_any";
      "simd_u8x16_all"; "simd_u8x16_first_set";
      (* RingBuf builtins — mutable fixed-capacity circular buffer *)
      "ring_buf_make"; "ring_buf_push"; "ring_buf_pop"; "ring_buf_get";
      "ring_buf_peek_oldest"; "ring_buf_peek_newest"; "ring_buf_size";
      "ring_buf_cap"; "ring_buf_clear"; "ring_buf_snapshot"; "ring_buf_to_list";
      "ring_buf_drop";
      (* Typed array builtins *)
      "typed_array_create"; "typed_array_get"; "typed_array_set";
      "typed_array_length"; "typed_array_from_list"; "typed_array_to_list";
      "typed_array_map"; "typed_array_filter"; "typed_array_fold"; "typed_array_slice";
      (* Misc builtins *)
      "tap"; "panic_"; "todo_"; "unreachable_"; "__show_elem";
      (* Crypto / hash builtins — C-level functions callable without a module qualifier.
         These appear unqualified in stdlib code (session.march, csrf.march, etc.)
         and must be treated as top-level to avoid ECallPtr generation. *)
      "hmac_sha256"; "pbkdf2_sha256";
      (* Missing here, every call was an indirect call, whose convention
         consumes its arguments, to a C entry that only reads them: the
         message (and key) of every MAC leaked.  NetFrame.mac_tag seals every
         cluster frame with it, so a node leaked two objects per frame it
         sent or received (specs/progress/2026-10-05-lab-leaderless-agents-leak.md).
         The other two were missing the same way. *)
      "hmac_sha256_bytes"; "stdlib_hmac_sha256"; "md5";
      "ed25519_seed_keypair"; "ed25519_sign"; "ed25519_verify"; "x25519";
      "mlkem768_keypair"; "mlkem768_encaps"; "mlkem768_decaps";
      "mldsa65_keypair"; "mldsa65_sign"; "mldsa65_verify";
      "sha256"; "sha512";
      "base64_encode"; "base64_decode";
      "random_bytes";
      "bytes_to_u8_arr"; "u8_arr_to_bytes"; "bytes_from_list";
      "stdlib_sha256"; "stdlib_sha512";
      "stdlib_base64_encode"; "stdlib_base64_decode";
      "stdlib_random_bytes";
      "random_int";
      (* System introspection builtins — eval-only in interpreter; in compiled mode
         these map to C stub functions that return sensible defaults. *)
      "sys_uptime_ms"; "sys_uptime_ns"; "sys_heap_bytes"; "sys_word_size";
      "sys_minor_gcs"; "sys_major_gcs";
      "sys_actor_count"; "sys_cpu_count";
      "sys_cpu_load_milli"; "sys_mem_total_bytes"; "sys_mem_available_bytes";
      "sys_os"; "sys_arch";
      (* march_version is not here: lower_expr folds every call to it into a
         string literal, so no compiled code references it. *)
      (* UUID / identity builtins *)
      "uuid_v4"; "uuid_v7"; "uuid_v7_at";
      (* DNS *)
      "dns_resolve";
      (* Session-typed channel builtins *)
      "chan_new"; "chan_send"; "chan_recv"; "chan_close";
      "chan_choose"; "chan_offer";
      (* Multi-party session type builtins *)
      "mpst_new"; "mpst_send"; "mpst_recv"; "mpst_close";
      (* Distributed OTP L4 — function-by-identity remote registry *)
      "remote_ref_hashes"; "remote_register_stub"; "remote_count";
      (* Vault.  Missing here, every call was lowered as a call_ptr through a
         closure value; codegen redirects that back to the vault arms
         (Llvm_emit's ECallPtr builtin arm), but Perceus and borrow inference
         still saw an indirect call and treated every argument as consumed,
         so [Borrow.extern_borrow_table]'s entries never applied: each
         Vault.get leaked its key (conduit's per-poll "paused:" ++ queue) and
         each Vault.set a reference to its value.  Impure by family
         ([Purity.impure_prefixes]), so DCE/CSE keep every call. *)
      "vault_new"; "vault_whereis"; "vault_acquire_typed";
      "vault_set"; "vault_set_ttl"; "vault_get";
      "vault_drop"; "vault_update"; "vault_put_new"; "vault_incr";
      "vault_push_capped"; "vault_size"; "vault_keys"; "vault_ns_set";
      "vault_ns_get"; "vault_ns_drop"; "vault_reap"; "vault_close";
      "vault_live_tables" ]

(* ── Phase 0: collect top-level names ────────────────────────────── *)

let collect_top_level_names (m : Tir.tir_module) : StringSet.t =
  let user_fns = List.fold_left (fun s fn ->
      StringSet.add fn.Tir.fn_name s
    ) StringSet.empty m.Tir.tm_fns in
  StringSet.union user_fns builtin_names

(* ── Phase 1: free variable analysis ─────────────────────────────── *)

(** Collect free variables of an expression.
    [bound] is the set of locally-bound names.
    [tl] is the set of top-level function names.
    Returns an association list of (name, ty) with no duplicates, sorted by name. *)
let free_vars_of_expr (top_level : StringSet.t) (body : Tir.expr) (params : Tir.var list) :
    Tir.var list =
  (* Result stored as a name→var map to preserve linearity and avoid duplicates *)
  let result : (string, Tir.var) Hashtbl.t = Hashtbl.create 8 in

  let add_fv (v : Tir.var) =
    if not (Hashtbl.mem result v.Tir.v_name) then
      Hashtbl.add result v.Tir.v_name v
  in

  let fv_var (v : Tir.var) (bound : StringSet.t) =
    if StringSet.mem v.Tir.v_name bound || StringSet.mem v.Tir.v_name top_level
       (* Collision-dispatch sentinels ([Mono] → [Llvm_dispatch]) are globally
          known callees resolved directly at LLVM emission — never free
          variables to capture into a closure. *)
       || Dispatch_registry.is_sentinel v.Tir.v_name then ()
    else add_fv v
  in

  let fv_atom (a : Tir.atom) (bound : StringSet.t) =
    match a with
    | Tir.AVar v -> fv_var v bound
    | Tir.ADefRef _ -> ()  (* global/top-level ref, not a local free var *)
    | Tir.ALit _ -> ()
  in

  let rec fv_expr (e : Tir.expr) (bound : StringSet.t) =
    match e with
    | Tir.EAtom a -> fv_atom a bound
    | Tir.EApp (f, args) ->
      fv_var f bound;
      List.iter (fun a -> fv_atom a bound) args
    | Tir.ECallPtr (f, args) ->
      fv_atom f bound;
      List.iter (fun a -> fv_atom a bound) args
    | Tir.ELet (v, e1, e2) ->
      fv_expr e1 bound;
      fv_expr e2 (StringSet.add v.Tir.v_name bound)
    | Tir.ELetRec (fns, body) ->
      let fn_names = List.fold_left (fun s fn -> StringSet.add fn.Tir.fn_name s)
          StringSet.empty fns in
      let inner = StringSet.union bound fn_names in
      List.iter (fun fn ->
        let inner_params = List.fold_left (fun s p -> StringSet.add p.Tir.v_name s)
            inner fn.Tir.fn_params in
        fv_expr fn.Tir.fn_body inner_params
      ) fns;
      fv_expr body inner
    | Tir.ECase (a, brs, def) ->
      fv_atom a bound;
      List.iter (fun (br : Tir.branch) ->
        let bound' = List.fold_left (fun s v -> StringSet.add v.Tir.v_name s)
            bound br.Tir.br_vars in
        fv_expr br.Tir.br_body bound'
      ) brs;
      (match def with Some e -> fv_expr e bound | None -> ())
    | Tir.ETuple atoms ->
      List.iter (fun a -> fv_atom a bound) atoms
    | Tir.ERecord fields ->
      List.iter (fun (_, a) -> fv_atom a bound) fields
    | Tir.EField (a, _) -> fv_atom a bound
    | Tir.EUpdate (a, fields) ->
      fv_atom a bound;
      List.iter (fun (_, a) -> fv_atom a bound) fields
    | Tir.EAlloc (_, args) | Tir.EStackAlloc (_, args) ->
      List.iter (fun a -> fv_atom a bound) args
    | Tir.EAllocHole (tok, _, args, _) ->
      Option.iter (fun a -> fv_atom a bound) tok;
      List.iter (fun a -> fv_atom a bound) args
    | Tir.ESetField (o, _, v) -> fv_atom o bound; fv_atom v bound
    | Tir.EFree a -> fv_atom a bound
    | Tir.EIncRC a | Tir.EAtomicIncRC a -> fv_atom a bound
    | Tir.EDecRC a | Tir.EAtomicDecRC a -> fv_atom a bound
    | Tir.EReuse (a, _, args) ->
      fv_atom a bound;
      List.iter (fun a -> fv_atom a bound) args
    | Tir.ESeq (e1, e2) ->
      fv_expr e1 bound;
      fv_expr e2 bound
  in

  (* Initial bound = the lambda's own params *)
  let initial_bound = List.fold_left (fun s p -> StringSet.add p.Tir.v_name s)
      StringSet.empty params in
  fv_expr body initial_bound;
  (* Return sorted by name for determinism *)
  let pairs = Hashtbl.fold (fun k v acc -> (k, v) :: acc) result [] in
  let sorted = List.sort (fun (a, _) (b, _) -> String.compare a b) pairs in
  List.map snd sorted

(** A detected lambda with its free variables. *)
type lambda_info = {
  lam_fn           : Tir.fn_def;           (* the original fn_def inside ELetRec *)
  lam_fvs          : Tir.var list;             (* free variables, sorted by name, with linearity preserved *)
  lam_is_recursive : bool;                 (* body refers to fn's own name *)
  lam_uid          : string;               (* [Tir_names.lam_uid]: the lambda's
                                              ordinal in its top-level host fn plus
                                              the host, so two local `fn go`s in
                                              different hosts stay distinct *)
  lam_host         : string;               (* the top-level fn it was found in *)
  lam_local_k      : int option;           (* a local NAMED fn (`fn go`): its
                                              ordinal among the host's locals of
                                              that source name ([Provenance.local_span]) *)
}

(** Collect all lambdas from all top-level fn bodies.

    [bound] tracks every name bound in the ENCLOSING lexical scope at the
    current point (the host fn's params, lets, case-arm vars, outer lambda
    names/params).  A lambda's free-var analysis must treat such a name as
    capturable even when a top-level fn shares it: local binders shadow
    top-level fns.  Before this, a stdlib HOF param captured by an inner
    lambda (e.g. `List.map`'s `f`, closed over by its `go` accumulator) was
    silently NOT captured whenever the user program defined a top-level fn
    of the same name — phase 3 then left the call as a direct `@f`, linking
    to the user's unrelated function (segfault when compiled; undefined
    `_f` at REPL-JIT dlopen).  Sibling of the phase-3 case-B shadowing fix
    below — this is the capture-side half. *)
let collect_lambdas (m : Tir.tir_module) (top_level : StringSet.t) : lambda_info list =
  let lambdas = ref [] in
  (* The top-level fn being walked and how many lambdas it has yielded so far:
     the two halves of every uid minted below. *)
  let host = ref "" and host_k = ref 0 in
  let fresh_lambda_uid () =
    let uid = Tir_names.lam_uid ~host:!host !host_k in
    incr host_k; uid in
  (* A local named fn keeps its source name, which many hosts (and one host,
     twice) can use: its provenance is looked up by host, source name and
     ordinal.  Everything lowering mints starts with ['$'] and is unique. *)
  (* A [go] and its TRMC helper [go$dps] are one declaration, so they are
     counted apart: the k-th of each is the host's k-th [go]. *)
  let local_counts : (string * bool, int) Hashtbl.t = Hashtbl.create 8 in
  let local_ordinal (name : string) : int option =
    if name <> "" && name.[0] = '$' then None
    else begin
      let key = (Provenance.source_name_of_local name, Provenance.is_dps_local name) in
      let k = Option.value ~default:0 (Hashtbl.find_opt local_counts key) in
      Hashtbl.replace local_counts key (k + 1);
      Some k
    end in

  let add_bound bound (vs : Tir.var list) =
    List.fold_left (fun s (v : Tir.var) -> StringSet.add v.Tir.v_name s) bound vs
  in

  let rec collect_expr (bound : StringSet.t) (e : Tir.expr) =
    match e with
    | Tir.ELetRec ([fn], Tir.EAtom (Tir.AVar ref_var))
      when fn.Tir.fn_name = ref_var.Tir.v_name ->
      (* Names bound in the enclosing scope shadow same-named top-level fns,
         so they must stay eligible for capture. *)
      let top_level_eff = StringSet.diff top_level bound in
      (* Check for self-recursion before excluding self from free vars.
         Detect recursion with fn.fn_name REMOVED from the top-level exclusion
         set: a local fn whose name collides with a top-level fn (e.g. a stdlib
         helper `go` and a user top-level `go`) would otherwise have its own
         self-reference dropped as a "top-level global", so recursion goes
         undetected — the lifted apply then never binds `self = $clo` and the
         self-call links to the SAME-NAMED top-level function (silently calling
         the wrong code). The capture set [fvs_raw] still uses the full
         [top_level_eff] so genuine top-level refs are not captured. *)
      let rec_fvs = free_vars_of_expr (StringSet.remove fn.Tir.fn_name top_level_eff)
                      fn.Tir.fn_body fn.Tir.fn_params in
      let is_recursive = List.exists (fun (v : Tir.var) -> v.Tir.v_name = fn.Tir.fn_name) rec_fvs in
      let fvs_raw = free_vars_of_expr top_level_eff fn.Tir.fn_body fn.Tir.fn_params in
      (* Exclude the function's own name from free variables: recursive
         calls use $clo in the lifted apply fn, so self-capture would
         create a circular allocation. *)
      let self_var : Tir.var = { Tir.v_name = fn.Tir.fn_name;
                                  v_ty = Tir.TPtr Tir.TUnit;
                                  v_lin = Tir.Unr } in
      let fvs = if is_recursive
                then free_vars_of_expr top_level_eff fn.Tir.fn_body
                       (self_var :: fn.Tir.fn_params)
                else fvs_raw in
      lambdas := { lam_fn = fn; lam_fvs = fvs; lam_is_recursive = is_recursive;
                   lam_uid = fresh_lambda_uid (); lam_host = !host;
                   lam_local_k = local_ordinal fn.Tir.fn_name } :: !lambdas;
      (* Recurse into the lambda body too — its own name and params are in
         scope there, on top of everything the enclosing scope bound. *)
      collect_expr (add_bound (StringSet.add fn.Tir.fn_name bound) fn.Tir.fn_params)
        fn.Tir.fn_body
    | Tir.ELetRec (fns, body) ->
      let bound' = List.fold_left (fun s fn -> StringSet.add fn.Tir.fn_name s)
          bound fns in
      List.iter (fun fn ->
        collect_expr (add_bound bound' fn.Tir.fn_params) fn.Tir.fn_body) fns;
      collect_expr bound' body
    | Tir.ELet (v, e1, e2) ->
      collect_expr bound e1;
      collect_expr (StringSet.add v.Tir.v_name bound) e2
    | Tir.ECase (_, brs, def) ->
      List.iter (fun (br : Tir.branch) ->
        collect_expr (add_bound bound br.Tir.br_vars) br.Tir.br_body) brs;
      (match def with Some e -> collect_expr bound e | None -> ())
    | Tir.ESeq (e1, e2) ->
      collect_expr bound e1; collect_expr bound e2
    | _ -> ()
  in

  let tl fn = Reuse_probe.per_name fn (fun n -> if StringSet.mem n top_level then [ Reuse_probe.S "t" ] else []) in
  List.iter (fun (fn : Tir.fn_def) ->
    Reuse_probe.work ~step:"collect" ~own:(fun () -> [ Reuse_probe.F fn ]) ~facts:(fun () -> tl fn) ~out:(fun _ -> []) fn.Tir.fn_name @@ fun () ->
    host := fn.Tir.fn_name; host_k := 0; Hashtbl.reset local_counts;
    collect_expr (add_bound StringSet.empty fn.Tir.fn_params) fn.Tir.fn_body)
    m.Tir.tm_fns;
  List.rev !lambdas

(* ── Phase 2: closure struct + lifted fn generation ──────────────── *)

(** Build the new top-level lifted fn and TDClosure type def for a lambda.

    Closure convention: field 0 of every closure struct is the apply fn ptr
    (typed TPtr TUnit).  The apply fn takes (ptr $clo, original_params) and
    loads its own free variables from $clo at entry.  This lets ECallPtr call
    uniformly through field 0 without knowing the specific lambda statically. *)
let lift_lambda (lam : lambda_info) : Tir.type_def * Tir.fn_def =
  let fn = lam.lam_fn in
  let fvs = lam.lam_fvs in
  let clo_name = Tir_names.clo_struct_name ~fn_name:fn.Tir.fn_name ~lam_uid:lam.lam_uid in
  let apply_name = Tir_names.apply_fn_name ~fn_name:fn.Tir.fn_name ~lam_uid:lam.lam_uid in
  (* TDClosure struct: [fn_ptr: TPtr(TUnit), fv0_ty, fv1_ty, ...] *)
  let td = Tir.TDClosure (clo_name, Tir.TPtr Tir.TUnit :: List.map (fun v -> v.Tir.v_ty) fvs) in
  (* $clo parameter — opaque pointer to the closure struct itself *)
  let clo_param = { Tir.v_name = Tir_names.clo_param_name; v_ty = Tir.TPtr Tir.TUnit; v_lin = Tir.Unr } in
  (* Wrap the original body with ELet bindings that load each free variable
     from the closure struct.  Field indices: fn_ptr=0, fv[i]=i+1.
     Prepend a binding [let fn_name = $clo] so that recursive self-calls
     inside the body (rewritten to ECallPtr by phase 3) dispatch correctly
     through the closure pointer without capturing self as a free variable. *)
  (* For recursive lambdas, bind fn_name = $clo so that self-calls in the
     body (converted to ECallPtr by phase 3) dispatch through the closure. *)
  let add_self_binding body =
    if lam.lam_is_recursive then
      let self_var = { Tir.v_name = fn.Tir.fn_name;
                       v_ty = Tir.TFn (List.map (fun v -> v.Tir.v_ty) fn.Tir.fn_params,
                                       fn.Tir.fn_ret_ty);
                       v_lin = Tir.Unr } in
      Tir.ELet (self_var, Tir.EAtom (Tir.AVar clo_param), body)
    else body
  in
  let wrapped_body =
    add_self_binding (
      List.fold_right (fun (i, (fv : Tir.var)) acc ->
          let field_name = Tir_names.fv_field (i + 1) in
          let load_expr  = Tir.EField (Tir.AVar clo_param, field_name) in
          Tir.ELet (fv, load_expr, acc)
        ) (List.mapi (fun i fv -> (i, fv)) fvs) fn.Tir.fn_body)
  in
  let apply_fn : Tir.fn_def = {
    fn_name   = apply_name;
    fn_params = clo_param :: fn.Tir.fn_params;
    fn_ret_ty = fn.Tir.fn_ret_ty;
    fn_body   = wrapped_body;
    (* This IS the synthesis site Tir_names.is_apply_fn / the former
       perceus.ml + llvm_emit.ml name-sniffing copies were detecting. *)
    fn_kind   = Tir.FnApply;
  } in
  (* A local named fn's span is its own declaration's, found through its
     host; never the span on record under its (shared) name. *)
  let span = Option.map (fun k ->
      Provenance.local_span ~host:lam.lam_host fn.Tir.fn_name k) lam.lam_local_k in
  Provenance.record apply_name ~host:lam.lam_host ~from:fn.Tir.fn_name ?span
    ~derived:(Provenance.Defun_of fn.Tir.fn_name) ~pass:"defun" ();
  (td, apply_fn)

(* ── Phase 3: expression rewriting ───────────────────────────────── *)

(** Rewrite expressions:
    - Lambda creation sites → EAlloc of closure struct
    - Indirect calls (EApp of TFn-typed non-top-level var) → ECallPtr *)
let rewrite_expr (known_lambdas : (string * lambda_info) list)
    (top_level : StringSet.t) (init_bound : StringSet.t) (e : Tir.expr) : Tir.expr =
  (* [bound] tracks the names of locally-bound variables (params, let bindings,
     case-arm pattern vars, recursive-fn names) in scope at the current point.
     A call whose callee is locally bound must dispatch through a closure
     pointer — see case B. *)
  let add_params bound params =
    List.fold_left (fun s (p : Tir.var) -> StringSet.add p.Tir.v_name s) bound params
  in
  let rec rw bound = function
    (* A. Lambda creation site *)
    | Tir.ELetRec ([fn], Tir.EAtom (Tir.AVar ref_var))
      when fn.Tir.fn_name = ref_var.Tir.v_name ->
      (* Use physical equality to match the exact fn_def collected during phase 1.
         This avoids confusing two inner functions with the same user-visible name
         (e.g. multiple modules defining [fn go] — one in stdlib/list.march and
         another in a user file).  The collect phase stores lam_fn = fn (the
         actual OCaml value from the ELetRec), so [lam.lam_fn == fn] is true
         only for the lambda that was collected from THIS exact ELetRec node. *)
      (match List.find_opt (fun (_, lam) -> lam.lam_fn == fn) known_lambdas with
       | Some (_, lam) ->
         let apply_name = Tir_names.apply_fn_name ~fn_name:fn.Tir.fn_name ~lam_uid:lam.lam_uid in
         let fn_ptr_atom = Tir.AVar { Tir.v_name = apply_name;
                                       v_ty = Tir.TPtr Tir.TUnit;
                                       v_lin = Tir.Unr } in
         let fv_atoms = List.map (fun (v : Tir.var) -> Tir.AVar v) lam.lam_fvs in
         let clo_name = Tir_names.clo_struct_name ~fn_name:fn.Tir.fn_name ~lam_uid:lam.lam_uid in
         Tir.EAlloc (Tir.TCon (clo_name, []), fn_ptr_atom :: fv_atoms)
       | None ->
         (* Not a known lambda — rewrite children *)
         let inner = add_params (StringSet.add fn.Tir.fn_name bound) fn.Tir.fn_params in
         Tir.ELetRec ([{ fn with Tir.fn_body = rw inner fn.Tir.fn_body }],
                      Tir.EAtom (Tir.AVar ref_var)))

    (* B. Indirect call: EApp of a non-top-level var that is either function-typed
       (TFn / TVar — TVar "_" occurs when type_map is empty, e.g. stdlib precompile)
       OR a locally-bound value (a closure whose function type was erased to a
       concrete type — e.g. a closure threaded through a tuple field, which the
       checker may have typed as String).  Without this conversion the call stays
       as a direct @go invocation — an undefined symbol — and, crucially, Perceus's
       EApp liveness ignores the callee, so the closure variable is dropped before
       the call (use-after-free).  Converting to ECallPtr is always safe for
       non-top-level vars: they must be closure pointers allocated by an earlier
       ELetRec, and locally-bound names that are called are necessarily callable
       (closures), never operators/builtins (which are never let/param-bound). *)
    | Tir.EApp (f_var, args)
      when (not (Dispatch_registry.is_sentinel f_var.Tir.v_name))
        && (StringSet.mem f_var.Tir.v_name bound
        || (not (StringSet.mem f_var.Tir.v_name top_level)
            && (match f_var.Tir.v_ty with Tir.TFn _ | Tir.TVar _ -> true | _ -> false))) ->
      (* A locally-bound name (ELetRec/let/param) is a closure pointer and MUST
         dispatch through ECallPtr — even when a top-level function shares the
         name.  Otherwise a stdlib helper's local `go` (the canonical accumulator
         idiom) compiles to a direct `@go` call that links to a USER top-level
         `go` of the same name, silently calling the wrong function (e.g.
         List.length returning 0).  Locally-bound names shadow top-level, so the
         `bound` check must take priority over the top-level check. *)
      Tir.ECallPtr (Tir.AVar f_var, args)

    (* Recurse into all other forms *)
    | Tir.ELetRec (fns, body) ->
      let bound' =
        List.fold_left (fun s fn -> StringSet.add fn.Tir.fn_name s) bound fns in
      let fns' = List.map (fun fn ->
          { fn with Tir.fn_body = rw (add_params bound' fn.Tir.fn_params) fn.Tir.fn_body })
          fns in
      Tir.ELetRec (fns', rw bound' body)
    | Tir.ELet (v, e1, e2) ->
      Tir.ELet (v, rw bound e1, rw (StringSet.add v.Tir.v_name bound) e2)
    | Tir.ECase (a, brs, def) ->
      let brs' = List.map (fun (br : Tir.branch) ->
          { br with Tir.br_body = rw (add_params bound br.Tir.br_vars) br.Tir.br_body }
        ) brs in
      Tir.ECase (a, brs', Option.map (rw bound) def)
    | Tir.ESeq (e1, e2) ->
      Tir.ESeq (rw bound e1, rw bound e2)
    | e -> e
  in
  rw init_bound e

(* ── Entry point ─────────────────────────────────────────────────── *)

let defunctionalize (m : Tir.tir_module) : Tir.tir_module =
  (* Phase 0: top-level names *)
  let top_level = collect_top_level_names m in

  (* Phase 1: collect all lambdas and their free variables.  A user extern
     (FFI) is a global C symbol, never a captured value: a lambda that calls
     [acc_push] must not copy it into its closure as a free variable (the
     apply fn would then load "[acc_push]" from [$clo] and the closure alloc
     would store [@acc_push], a symbol nothing defines — only the extern's
     [ed_c_name] exists).  Exempt externs from capture only: [rewrite_expr]
     still turns the call into [ECallPtr], the shape a direct extern call
     already has, which Perceus ([env.extern_names]) and codegen
     ([extern_map]) resolve to the C symbol.  Shadowing still works: a local
     binding named like an extern is removed via [top_level_eff]. *)
  let capture_exempt =
    List.fold_left (fun s (ed : Tir.extern_decl) ->
      StringSet.add ed.Tir.ed_march_name s) top_level m.Tir.tm_externs in
  let lambdas = collect_lambdas m capture_exempt in
  let known_lambdas = List.map (fun lam -> (lam.lam_fn.Tir.fn_name, lam)) lambdas in

  (* Phase 2: generate closure structs and lifted fns *)
  let lam_items lam = Reuse_probe.F lam.lam_fn :: Reuse_probe.N lam.lam_uid
    :: Reuse_probe.flag lam.lam_is_recursive :: List.map (fun v -> Reuse_probe.V v) lam.lam_fvs in
  let (new_types, new_fns) = List.split (List.map (fun lam ->
      Reuse_probe.work ~step:"lift" ~own:(fun () -> lam_items lam)
        ~out:(fun (t, f) -> [ Reuse_probe.D t; Reuse_probe.F f ]) lam.lam_uid
        (fun () -> lift_lambda lam)) lambdas) in
  let lam_tbl = Hashtbl.create 1024 in
  if Reuse_probe.dig then List.iter (fun (n, l) -> Hashtbl.add lam_tbl n l) known_lambdas;
  let rw_facts fn () =
    Reuse_probe.per_name fn (fun n ->
        (if StringSet.mem n top_level then [ Reuse_probe.S "t" ] else [])
        @ (match List.rev (Hashtbl.find_all lam_tbl n) with [] -> [] | l :: _ ->
            Reuse_probe.N l.lam_uid :: List.map (fun v -> Reuse_probe.V v) l.lam_fvs)) in

  (* Phase 3: rewrite all top-level fn bodies.  The initial bound set is the
     function's own parameters, so a call to a function-typed parameter whose
     type was erased still dispatches indirectly. *)
  let params_set fn =
    List.fold_left (fun s (p : Tir.var) -> StringSet.add p.Tir.v_name s)
      StringSet.empty fn.Tir.fn_params
  in
  let rewritten_fns = List.map (fun fn -> Reuse_probe.fn_ "rewrite" ~facts:(rw_facts fn) (fun fn ->
      { fn with Tir.fn_body =
          rewrite_expr known_lambdas top_level (params_set fn) fn.Tir.fn_body }) fn
    ) m.Tir.tm_fns in
  (* Also rewrite lifted apply fns (to handle nested lambdas) *)
  let rewritten_new_fns = List.map (fun fn -> Reuse_probe.fn_ "rewrite" ~facts:(rw_facts fn) (fun fn ->
      { fn with Tir.fn_body =
          rewrite_expr known_lambdas top_level (params_set fn) fn.Tir.fn_body }) fn
    ) new_fns in

  {
    m with
    Tir.tm_fns   = rewritten_fns @ rewritten_new_fns;
    Tir.tm_types = m.Tir.tm_types @ new_types;
  }
