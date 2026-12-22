(** Secret-safe subprocess runner for forge/tasks/forge_registry.march — the client
    that speaks forgepm's publish/retire HTTP API (see
    forgepm/specs/forge-publish-client.md). The API token must never appear
    in a shell command string or the child process's argv (both are visible
    via `ps` to any local user) — only in the child's environment block, via
    Unix.create_process_env's explicit env parameter. The child inherits our
    own stdin/stdout/stderr file descriptors directly (no pipes), so
    registry.march's own println output reaches the terminal as-is and there
    is no risk of the classic two-pipe read deadlock a naive pipe-capture
    implementation could hit. *)

(** HTTPS-by-default gate (Global Constraints / spec §8). Called before any
    network action. `insecure` is true when the caller passed --insecure or
    set FORGE_INSECURE=1. *)
let validate_registry_url ~registry ~insecure =
  match String.length registry >= 7 && String.sub registry 0 7 = "http://" with
  | true when not insecure ->
    Error (Printf.sprintf
      "refusing to use insecure registry %s without --insecure (or FORGE_INSECURE=1)"
      registry)
  | _ ->
    if String.length registry >= 8 && String.sub registry 0 8 = "https://" then Ok ()
    else if String.length registry >= 7 && String.sub registry 0 7 = "http://" then Ok () (* insecure=true, already allowed above *)
    else Error (Printf.sprintf "registry URL must start with http:// or https://: %s" registry)

(** Build the child env array for a `fetch` action of a pre-compiled client
    ([Registry_binary.get]).  GETs [url] over native HTTP/TLS and writes the raw
    body to [out].  Returned as a full env array (inherited env + our vars)
    ready for [Unix.create_process_env]; secrets are irrelevant for reads. *)
let client_env vars =
  let stdlib_env =
    match Archive_store.find_stdlib_dir () with
    | None -> []
    | Some p -> [ "MARCH_STDLIB=" ^ p ]
  in
  let base_env =
    vars @ stdlib_env
  in
  let inherited =
    List.filter
      (fun kv -> not (String.length kv >= 12 && String.sub kv 0 12 = "FORGE_TOKEN="))
      (Array.to_list (Unix.environment ()))
  in
  Array.of_list (inherited @ base_env)

let fetch_env ~url ~out =
  client_env [ "FORGE_ACTION=fetch"; "FORGE_URL=" ^ url; "FORGE_OUT=" ^ out ]

(** The same for a `fetch_many` action: requests in file [list], statuses to
    file [result]. *)
let fetch_many_env ~list ~result =
  client_env [ "FORGE_ACTION=fetch_many"; "FORGE_LIST=" ^ list; "FORGE_RESULT=" ^ result ]

(** The inherited environment minus FORGE_TOKEN: the key reaches the child
    on stdin only, so it must not ride along in the env block either (on
    macOS, `ps eww` shows a process's environment to its user). *)
let child_base_env () =
  Array.of_list
    (List.filter
       (fun kv -> not (String.length kv >= 12 && String.sub kv 0 12 = "FORGE_TOKEN="))
       (Array.to_list (Unix.environment ())))

let stdlib_env_list () =
  match Archive_store.find_stdlib_dir () with
  | None -> []
  | Some p -> [ "MARCH_STDLIB=" ^ p ]

(** Spawn [binary] with [env], writing [stdin_data] to its stdin through a
    pipe. With [~capture:true] its stdout is read through a pipe and returned;
    otherwise it inherits ours. stderr is always inherited. Returns
    (exit code, captured stdout). Secrets go only through [stdin_data]. *)
let spawn_with_stdin ~binary ~env ~stdin_data ~capture =
  let (in_r, in_w) = Unix.pipe ~cloexec:true () in
  let (out_r, out_w) =
    if capture then Unix.pipe ~cloexec:true () else (Unix.stdin, Unix.stdout)
  in
  let pid = Unix.create_process_env binary [| binary |] env in_r out_w Unix.stderr in
  Unix.close in_r;
  if capture then Unix.close out_w;
  (* The child reads its stdin lines before doing anything else, and they are
     a few hundred bytes, so writing all of it first can't deadlock. *)
  let oc = Unix.out_channel_of_descr in_w in
  (* A child that exits without reading would otherwise SIGPIPE us. *)
  let prev_pipe = Sys.signal Sys.sigpipe Sys.Signal_ignore in
  (try output_string oc stdin_data; close_out oc with Sys_error _ -> ());
  Sys.set_signal Sys.sigpipe prev_pipe;
  let captured =
    if not capture then ""
    else begin
      let ic = Unix.in_channel_of_descr out_r in
      let buf = Buffer.create 1024 in
      (try while true do Buffer.add_channel buf ic 1 done with End_of_file -> ());
      close_in ic;
      Buffer.contents buf
    end
  in
  let (_, status) = Unix.waitpid [] pid in
  let code =
    match status with
    | Unix.WEXITED n -> n
    | Unix.WSIGNALED _ | Unix.WSTOPPED _ -> 3
  in
  (code, captured)

(** Run [f] with a working client. *)
let with_client ~what f =
  match Net_gate.permit ~what
          ~remedy:"Talking to a registry needs network access." with
  | Error e -> Error e
  | Ok () -> Result.map f (Registry_binary.get ())

(** Run the embedded registry.march task with FORGE_ACTION=<action>. Returns
    the subprocess's exit code (0/1/2/3/4/5 per registry.march's convention).
    [token] goes ONLY to the child's stdin; [extra_env] holds non-secret
    values. Output goes straight to our terminal. *)
let run_action ~action ~token ~registry ~pkg_dir ~extra_env =
  let r =
    with_client ~what:(Printf.sprintf "%s to %s" action registry) (fun binary ->
        let base_env =
          [ "FORGE_ACTION=" ^ action;
            "FORGE_REGISTRY=" ^ registry;
            "FORGE_PKG_DIR=" ^ pkg_dir ]
          @ List.map (fun (k, v) -> k ^ "=" ^ v) extra_env
          @ stdlib_env_list ()
        in
        let env = Array.append (child_base_env ()) (Array.of_list base_env) in
        fst (spawn_with_stdin ~binary ~env ~stdin_data:(token ^ "\n") ~capture:false))
  in
  match r with
  | Ok code -> code
  | Error e -> prerr_endline ("error: " ^ e); 1

(** One HTTP request through an already-compiled client's `request` action
    (see [with_client]), with the response captured rather than printed (it
    may hold a new key). [token] ("" for none) and [body] (one line, e.g.
    compact JSON) go to the child's stdin. Returns [Ok (status, body)], or
    [Error] on a transport or setup failure. *)
let request_on ~binary ~meth ~url ~token ~content_type ~body =
  if String.contains body '\n' || String.contains token '\n' then
    Error "internal: request body and token must be one line"
  else
    let base_env =
      [ "FORGE_ACTION=request"; "FORGE_METHOD=" ^ meth; "FORGE_URL=" ^ url;
        "FORGE_CONTENT_TYPE=" ^ content_type ]
      @ stdlib_env_list ()
    in
    let env = Array.append (child_base_env ()) (Array.of_list base_env) in
    match spawn_with_stdin ~binary ~env ~stdin_data:(token ^ "\n" ^ body ^ "\n") ~capture:true with
    | (0, out) ->
      (match String.index_opt out '\n' with
       | None -> Error "malformed response from the registry client"
       | Some i ->
         (match int_of_string_opt (String.trim (String.sub out 0 i)) with
          | None -> Error "malformed response from the registry client"
          | Some st -> Ok (st, String.sub out (i + 1) (String.length out - i - 1))))
    | (_, out) ->
      (* Non-zero exit: the client's output is a transport/usage message,
         never a response body, so it is safe to show. *)
      Error (let m = String.trim out in if m = "" then "the registry client failed" else m)
