(** forge retire — retire a published version of the current package.

    forge retire <VERSION> [--reason TEXT] [--registry URL] [--insecure]

    Runs from a package directory (reads ./forge.toml to determine the
    package name). See forgepm/specs/forge-publish-client.md §2.2 for the
    registry contract this drives. *)

let run ~version ~reason ~registry ~insecure () =
  match Project.load () with
  | Error msg -> Error msg
  | Ok proj ->
    if version = "" then
      Error "a version to retire is required"
    else begin
      let registry_url = Forge_auth.registry_of_flag registry in
      match Registry_client.validate_registry_url ~registry:registry_url ~insecure with
      | Error msg -> Error msg
      | Ok () ->
        match Forge_auth.resolve ~registry:registry_url ~perm:"retire" with
        | Error msg -> Error msg
        | Ok auth ->
          Printf.printf "retiring %s %s...\n%!" proj.Project.name version;
          let rc =
            Registry_client.run_action ~action:"retire" ~token:auth.Forge_auth.token
              ~registry:registry_url ~pkg_dir:proj.Project.root
              ~extra_env:[ ("FORGE_VERSION", version); ("FORGE_REASON", reason) ]
          in
          if rc = 0 then Ok ()
          else
            (match rc, Forge_auth.expired_hint auth with
             | 4, Some hint -> Error hint
             | _ -> Error (Printf.sprintf "retire failed (exit %d) — see output above" rc))
    end
