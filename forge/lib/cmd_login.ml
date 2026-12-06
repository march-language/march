(** forge login — exchange email + password + 2FA code for a short-lived
    publish key, stored in the OS credential store (forgepm
    specs/2026-12-04-forge-login-key-expiry.md §6.1, §14).

    forge login [--registry URL] [--ttl-days N] [--recovery-code]
                [--allow-retire] [--insecure]

    Human-only by design:
    - Every prompt is on /dev/tty. With no controlling terminal it refuses
      before touching the network, and there is no flag, env var or stdin
      route for the password or code.
    - The password and code go to the registry client on its stdin, never in
      argv or the environment.
    - The key goes straight from the response into the credential store. It is
      never printed, logged or written to a file.
    - http:// is refused except to localhost (with --insecure): this request
      carries a password. *)

let login_path = "/api/v1/auth/login"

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

(** Stricter than [Registry_client.validate_registry_url]: a password must
    never cross plain HTTP to anything but this machine. *)
let check_login_url ~registry ~insecure =
  if starts_with ~prefix:"https://" registry then Ok ()
  else if starts_with ~prefix:"http://" registry then
    if not (is_local_host (url_host registry)) then
      Error (Printf.sprintf
               "refusing to send your password over plain http to %s: forge login \
                needs https (http:// is allowed only for localhost, with --insecure)"
               registry)
    else if not insecure then
      Error "http:// registry: pass --insecure to log in to a local dev registry"
    else Ok ()
  else Error (Printf.sprintf "registry URL must start with https://: %s" registry)

(** Server error JSON -> one line for the user. The body of a failed login
    never holds a key (forgepm returns the key only in the 201 body), but scrub
    anything key-shaped anyway rather than trust that. *)
let error_line status body =
  let field k =
    match Yojson.Safe.from_string body with
    | `Assoc kv -> (match List.assoc_opt k kv with Some (`String v) -> v | _ -> "")
    | _ -> ""
    | exception Yojson.Json_error _ -> ""
  in
  let code = field "error" and msg = field "message" in
  let friendly =
    match code with
    | "invalid_credentials" -> "wrong email, password or 2FA code"
    | "2fa_required" -> "this account has no 2FA. Turn on two-factor authentication in your account settings on the website first"
    | "locked" -> "too many failed 2FA attempts; the account is locked for a few minutes"
    | "bad_request" -> if msg <> "" then msg else "the registry rejected the request"
    | _ when status = 429 -> "too many login attempts; wait a minute and try again"
    | _ -> if msg <> "" then msg else Printf.sprintf "the registry returned HTTP %d" status
  in
  Redact.keys friendly

let hostname () = try Unix.gethostname () with Unix.Unix_error _ -> "unknown host"

let login_body ~email ~password ~second ~recovery ~ttl_days ~allow_retire =
  let perms = if allow_retire then [ `String "publish"; `String "retire" ] else [ `String "publish" ] in
  Yojson.Safe.to_string
    (`Assoc
       ([ ("email", `String email); ("password", `String password) ]
        @ [ ((if recovery then "recovery_code" else "otp"), `String second) ]
        @ [ ("key_name", `String ("forge login on " ^ hostname ()));
            ("permissions", `List perms);
            ("ttl_days", `Int ttl_days) ]))

let parse_success body =
  match Yojson.Safe.from_string body with
  | `Assoc kv ->
    let str k = match List.assoc_opt k kv with Some (`String v) -> v | _ -> "" in
    if str "key" = "" || str "id" = "" then None
    else Some (str "key", str "id", str "expires_at")
  | _ -> None
  | exception Yojson.Json_error _ -> None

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

let run ~registry ~ttl_days ~recovery_code ~allow_retire ~insecure () =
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
    let answers =
      Fun.protect ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ())
        (fun () ->
           Tty.write_all fd (Printf.sprintf "Logging in to %s\n" registry);
           match Tty.prompt fd "Email: " with
           | Error e -> Error e
           | Ok email when email = "" -> Error "an email is required"
           | Ok email ->
             match Tty.prompt fd ~secret:true "Password: " with
             | Error e -> Error e
             | Ok password ->
               let label = if recovery_code then "Recovery code: " else "2FA code: " in
               match Tty.prompt fd ~secret:true label with
               | Error e -> Error e
               | Ok second -> Ok (email, password, String.trim second))
    in
    match answers with
    | Error e -> Error e
    | Ok (email, password, second) ->
      let previous =
        match Credential_store.load ~registry with Ok p -> p | Error _ -> None
      in
      let body = login_body ~email ~password ~second ~recovery:recovery_code
          ~ttl_days ~allow_retire in
      let result =
        Registry_client.with_client ~what:("forge login to " ^ registry) (fun binary ->
            match Registry_client.request_on ~binary ~meth:"POST"
                    ~url:(registry ^ login_path) ~token:""
                    ~content_type:"application/json" ~body with
            | Error e -> Error ("could not reach the registry: " ^ Redact.keys e)
            | Ok (201, resp) ->
              (match parse_success resp with
               | None -> Error "the registry's login response was malformed (no key stored)"
               | Some (key, key_id, expires_at) ->
                 let entry = { Credential_store.key; key_id; email; expires_at } in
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
                    Ok (email, expires_at)))
            | Ok (st, resp) -> Error ("login failed: " ^ error_line st resp))
      in
      match result with
      | Error e -> Error e
      | Ok (Error e) -> Error e
      | Ok (Ok (email, expires_at)) ->
        Printf.printf "Logged in to %s as %s. Key expires %s; stored in the %s.\n%!"
          registry email (Forge_auth.date_part expires_at)
          (Credential_store.backend_name ());
        Ok ()
