(** forge logout — revoke this machine's login key on the registry and remove
    it from the OS credential store (forgepm
    specs/2026-12-04-forge-login-key-expiry.md §6.3).

    forge logout [--registry URL] [--insecure]

    The local entry is removed even if the registry can't be reached, with a
    warning to revoke the key on the website. *)

let run ~registry ~insecure () =
  let registry = Cmd_login.strip_slash (Forge_auth.registry_of_flag registry) in
  match Credential_store.load ~registry with
  | Error m -> Error m
  | Ok None ->
    Printf.printf "Not logged in to %s.\n%!" registry;
    Ok ()
  | Ok (Some e) ->
    let revoked =
      match Registry_client.validate_registry_url ~registry ~insecure with
      | Error m -> Error m
      | Ok () when e.Credential_store.key_id = "" -> Error "no key id stored"
      | Ok () ->
        let url = registry ^ "/api/v1/keys/" ^ e.Credential_store.key_id in
        match Registry_client.with_client ~what:("forge logout from " ^ registry)
                (fun binary ->
                   Registry_client.request_on ~binary ~meth:"DELETE" ~url
                     ~token:e.Credential_store.key ~content_type:"" ~body:"") with
        | Error m | Ok (Error m) -> Error (Redact.keys m)
        | Ok (Ok (204, _)) -> Ok "revoked on the registry"
        | Ok (Ok (401, _)) -> Ok "already expired or revoked on the registry"
        | Ok (Ok (st, _)) -> Error (Printf.sprintf "the registry returned HTTP %d" st)
    in
    (match revoked with
     | Ok _ -> ()
     | Error m ->
       Printf.eprintf
         "warning: could not revoke the key on %s (%s). Revoke it on the website \
          under API keys (key id %s, ending %s).\n%!"
         registry m e.Credential_store.key_id
         (Credential_store.key_hint e.Credential_store.key));
    match Credential_store.delete ~registry with
    | Error m -> Error m
    | Ok () ->
      Printf.printf "Logged out of %s%s.\n%!" registry
        (match revoked with Ok what -> " (key " ^ what ^ ")" | Error _ -> "");
      Ok ()
