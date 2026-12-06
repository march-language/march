(** forge login — log in through the browser and store a short-lived publish
    key in the OS credential store (forgepm
    specs/2026-12-04-forge-login-key-expiry.md §5.3, §6.1, §14).

    forge login [--registry URL] [--ttl-days N] [--allow-retire] [--insecure]

    Device-code flow, like `gh auth login`:
    1. POST /api/v1/auth/device -> a secret device_code and a short user_code.
    2. Show the user_code, wait for Enter on /dev/tty, open the verification
       URL in the browser. The user signs in to the registry as usual
       (password + 2FA there, never here) and approves.
    3. Poll /api/v1/auth/device/token until the key arrives (or a denial or
       expiry), then store it. It is never printed, logged or written to a
       file.

    The Enter prompt needs a controlling terminal, so a script, pipe, CI job or
    coding agent can't start logins. The device_code travels to the registry
    client on stdin, never in argv or the environment. http:// is refused
    except to localhost (with --insecure). *)

let start_path = "/api/v1/auth/device"
let token_path = "/api/v1/auth/device/token"

let strip_slash s =
  if String.length s > 0 && s.[String.length s - 1] = '/' then
    String.sub s 0 (String.length s - 1)
  else s

(** Host part of an http(s) URL, lowercased, brackets kept for IPv6. *)
let url_host url =
  let after =
    match String.index_opt url ':' with
    | Some i when i + 3 <= String.length url && String.sub url i 3 = "://" ->
      String.sub url (i + 3) (String.length url - i - 3)
    | _ -> url
  in
  let stop =
    if String.length after > 0 && after.[0] = '[' then
      (match String.index_opt after ']' with Some j -> j + 1 | None -> String.length after)
    else
      let cut c = match String.index_opt after c with Some j -> j | None -> String.length after in
      min (cut '/') (min (cut ':') (cut '?'))
  in
  String.lowercase_ascii (String.sub after 0 stop)

let is_local_host h =
  h = "localhost" || h = "127.0.0.1" || h = "[::1]"
  || (String.length h > 10 && String.sub h (String.length h - 10) 10 = ".localhost")

let starts_with ~prefix s =
  String.length s >= String.length prefix
  && String.sub s 0 (String.length prefix) = prefix

(** Stricter than [Registry_client.validate_registry_url]: the device code
    and the key must never cross plain HTTP to anything but this machine. *)
let check_login_url ~registry ~insecure =
  if starts_with ~prefix:"https://" registry then Ok ()
  else if starts_with ~prefix:"http://" registry then
    if not (is_local_host (url_host registry)) then
      Error (Printf.sprintf
               "refusing to log in over plain http to %s: forge login needs https \
                (http:// is allowed only for localhost, with --insecure)"
               registry)
    else if not insecure then
      Error "http:// registry: pass --insecure to log in to a local dev registry"
    else Ok ()
  else Error (Printf.sprintf "registry URL must start with https://: %s" registry)

let json_field body k =
  match Yojson.Safe.from_string body with
  | `Assoc kv -> (match List.assoc_opt k kv with Some (`String v) -> v | _ -> "")
  | _ -> ""
  | exception Yojson.Json_error _ -> ""

let json_int body k ~default =
  match Yojson.Safe.from_string body with
  | `Assoc kv -> (match List.assoc_opt k kv with Some (`Int n) -> n | _ -> default)
  | _ -> default
  | exception Yojson.Json_error _ -> default

(** Server error JSON -> one line for the user. Error bodies never hold a key
    (the registry returns it only in the 201), but scrub anything key-shaped
    anyway rather than trust that. *)
let error_line status body =
  let code = json_field body "error" and msg = json_field body "message" in
  let friendly =
    match code with
    | "access_denied" -> "the login was denied in the browser"
    | "expired_token" -> "the login expired before it was approved. Run `forge login` again"
    | "bad_request" -> if msg <> "" then msg else "the registry rejected the request"
    | _ when status = 429 -> "too many requests; wait a minute and try again"
    | _ -> if msg <> "" then msg else Printf.sprintf "the registry returned HTTP %d" status
  in
  Redact.keys friendly

let hostname () = try Unix.gethostname () with Unix.Unix_error _ -> "unknown host"

let start_body ~ttl_days ~allow_retire =
  let perms = if allow_retire then [ `String "publish"; `String "retire" ] else [ `String "publish" ] in
  Yojson.Safe.to_string
    (`Assoc [ ("key_name", `String ("forge on " ^ hostname ()));
              ("permissions", `List perms);
              ("ttl_days", `Int ttl_days) ])

let poll_body device_code =
  Yojson.Safe.to_string (`Assoc [ ("device_code", `String device_code) ])

type started = {
  device_code : string;   (** secret: only ever in a request body on stdin *)
  user_code : string;
  verification_uri : string;
  verification_uri_complete : string;
  interval : int;
  expires_in : int;
}

let parse_start body =
  let dc = json_field body "device_code" and uc = json_field body "user_code" in
  let uri = json_field body "verification_uri" in
  if dc = "" || uc = "" || uri = "" then None
  else
    let complete = json_field body "verification_uri_complete" in
    Some { device_code = dc; user_code = uc; verification_uri = uri;
           verification_uri_complete = (if complete = "" then uri else complete);
           interval = max 1 (json_int body "interval" ~default:5);
           expires_in = max 30 (json_int body "expires_in" ~default:600) }

let parse_success body =
  let key = json_field body "key" and id = json_field body "id" in
  if key = "" || id = "" then None
  else Some (key, id, json_field body "expires_at", json_field body "username")

(** Best effort: revoke the key this login replaces, so re-running
    `forge login` doesn't leave live keys behind. *)
let revoke_previous ~binary ~registry (old : Credential_store.entry) =
  if old.Credential_store.key_id = "" then ()
  else
    let url = strip_slash registry ^ "/api/v1/keys/" ^ old.Credential_store.key_id in
    match Registry_client.request_on ~binary ~meth:"DELETE" ~url
            ~token:old.Credential_store.key ~content_type:"" ~body:"" with
    | Ok (st, _) when st = 204 || st = 401 || st = 404 -> ()
    | Ok (st, _) ->
      Printf.eprintf "warning: could not revoke the previous key (HTTP %d); \
                      revoke it on the website under API keys\n%!" st
    | Error _ ->
      prerr_endline "warning: could not revoke the previous key; revoke it on \
                     the website under API keys"

(** Open [url] in the default browser. The URL carries only the public
    user_code, so argv is fine. Returns false when no opener worked. *)
let open_browser url =
  let opener = if Sys.file_exists "/usr/bin/open" then "/usr/bin/open" else "xdg-open" in
  match Unix.openfile "/dev/null" [ Unix.O_RDWR; Unix.O_CLOEXEC ] 0 with
  | exception Unix.Unix_error _ -> false
  | null ->
    let ok =
      match Unix.create_process opener [| opener; url |] null null null with
      | pid -> (match Unix.waitpid [] pid with (_, Unix.WEXITED 0) -> true | _ -> false)
      | exception Unix.Unix_error _ -> false
    in
    Unix.close null;
    ok

type poll_outcome = Got of string * string * string * string | Failed of string

(** Poll until approval, denial, expiry or [deadline]. RFC 8628: wait
    [interval] between polls, +5s on every slow_down. *)
let rec poll_loop ~binary ~registry ~device_code ~interval ~deadline ~transport_errors =
  if Unix.gettimeofday () > deadline then
    Failed "the login expired before it was approved. Run `forge login` again"
  else begin
    Unix.sleepf (float_of_int interval);
    match Registry_client.request_on ~binary ~meth:"POST" ~url:(registry ^ token_path)
            ~token:"" ~content_type:"application/json" ~body:(poll_body device_code) with
    | Error e ->
      if transport_errors >= 5 then Failed ("could not reach the registry: " ^ Redact.keys e)
      else poll_loop ~binary ~registry ~device_code ~interval ~deadline
          ~transport_errors:(transport_errors + 1)
    | Ok (201, resp) ->
      (match parse_success resp with
       | Some (key, id, exp, user) -> Got (key, id, exp, user)
       | None -> Failed "the registry's login response was malformed (no key stored)")
    | Ok (st, resp) ->
      (match json_field resp "error" with
       | "authorization_pending" ->
         poll_loop ~binary ~registry ~device_code ~interval ~deadline ~transport_errors:0
       | "slow_down" ->
         poll_loop ~binary ~registry ~device_code ~interval:(interval + 5) ~deadline ~transport_errors:0
       | _ when st = 429 ->
         poll_loop ~binary ~registry ~device_code ~interval:(interval + 5) ~deadline ~transport_errors:0
       | _ -> Failed ("login failed: " ^ error_line st resp))
  end

let run ~registry ~ttl_days ~allow_retire ~insecure () =
  let registry = strip_slash (Forge_auth.registry_of_flag registry) in
  match check_login_url ~registry ~insecure with
  | Error m -> Error m
  | Ok () ->
  if ttl_days < 1 || ttl_days > 90 then
    Error "--ttl-days must be between 1 and 90 (login keys are capped at 90 days)"
  else
  (* The TTY check comes before any network or credential-store access. *)
  match Tty.open_tty () with
  | Error m -> Error m
  | Ok fd ->
    Fun.protect ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ())
      (fun () ->
         let previous =
           match Credential_store.load ~registry with Ok p -> p | Error _ -> None
         in
         let result =
           Registry_client.with_client ~what:("forge login to " ^ registry) (fun binary ->
               match Registry_client.request_on ~binary ~meth:"POST" ~url:(registry ^ start_path)
                       ~token:"" ~content_type:"application/json"
                       ~body:(start_body ~ttl_days ~allow_retire) with
               | Error e -> Error ("could not reach the registry: " ^ Redact.keys e)
               | Ok (200, resp) ->
                 (match parse_start resp with
                  | None -> Error "the registry's response to starting a login was malformed"
                  | Some st ->
                    Tty.write_all fd
                      (Printf.sprintf "Logging in to %s\n\nYour one-time code: %s\n\n\
                                       Press Enter to open %s in your browser... "
                         registry st.user_code st.verification_uri);
                    (match Tty.prompt fd "" with
                     | Error e -> Error e
                     | Ok _ ->
                       if not (open_browser st.verification_uri_complete) then
                         Tty.write_all fd
                           (Printf.sprintf "Could not open a browser. Open %s and enter the code.\n"
                              st.verification_uri)
                       else
                         Tty.write_all fd
                           (Printf.sprintf "Opened your browser. (On another device? Go to %s.)\n"
                              st.verification_uri);
                       Tty.write_all fd "Waiting for you to approve the login in the browser...\n";
                       let deadline = Unix.gettimeofday () +. float_of_int st.expires_in in
                       match poll_loop ~binary ~registry ~device_code:st.device_code
                               ~interval:st.interval ~deadline ~transport_errors:0 with
                       | Failed m -> Error m
                       | Got (key, key_id, expires_at, username) ->
                         let entry = { Credential_store.key; key_id; username; expires_at } in
                         (match Credential_store.save ~registry entry with
                          | Error m ->
                            (* Don't leave an unreachable live key on the server. *)
                            ignore (Registry_client.request_on ~binary ~meth:"DELETE"
                                      ~url:(registry ^ "/api/v1/keys/" ^ key_id) ~token:key
                                      ~content_type:"" ~body:"");
                            Error (m ^ " (the new key was revoked)")
                          | Ok () ->
                            (match previous with
                             | Some old when old.Credential_store.key_id <> key_id ->
                               revoke_previous ~binary ~registry old
                             | _ -> ());
                            Ok (username, expires_at))))
               | Ok (st, resp) -> Error ("could not start a login: " ^ error_line st resp))
         in
         match result with
         | Error e -> Error e
         | Ok (Error e) -> Error e
         | Ok (Ok (username, expires_at)) ->
           Printf.printf "Logged in to %s as %s. Key expires %s; stored in the %s.\n%!"
             registry (if username = "" then "you" else username)
             (Forge_auth.date_part expires_at) (Credential_store.backend_name ());
           Ok ())
