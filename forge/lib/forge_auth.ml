(** Which API key `forge publish` / `forge retire` use (forgepm
    specs/2026-12-04-forge-login-key-expiry.md §6.2, §14.4):

    1. the OS credential store entry for the registry (`forge login`);
    2. FORGE_TOKEN, but only when CI is detected (CI or GITHUB_ACTIONS is
       "true"/"1"). Outside CI it is ignored, with a warning to unset it, so a
       stray export in a shell profile is inert;
    3. otherwise: "Run `forge login`."

    Nothing here prints a key. *)

let default_registry = "https://forgepm.org"

let registry_of_flag = function
  | Some r -> r
  | None ->
    (match Sys.getenv_opt "FORGE_REGISTRY" with
     | Some r when String.trim r <> "" -> r
     | _ -> default_registry)

let truthy = function
  | Some v ->
    let v = String.lowercase_ascii (String.trim v) in
    v = "true" || v = "1"
  | None -> false

let ci_detected () =
  truthy (Sys.getenv_opt "CI") || truthy (Sys.getenv_opt "GITHUB_ACTIONS")

type choice = Use_stored | Use_env | Use_none

(** Pure decision, for tests. Returns the choice and whether to warn that an
    exported FORGE_TOKEN is being ignored. *)
let decide ~have_stored ~env_token ~ci =
  let has_env = String.trim env_token <> "" in
  let warn = has_env && not ci in
  if have_stored then (Use_stored, warn)
  else if has_env && ci then (Use_env, false)
  else (Use_none, warn)

let ignored_env_warning =
  "warning: ignoring FORGE_TOKEN: it is honoured only in CI (CI=true or \
   GITHUB_ACTIONS=true). Locally, `forge login` stores your key in the OS \
   credential store. Remove FORGE_TOKEN from your environment and shell \
   profile (an exported key is readable by every program you run, coding \
   agents included)."

type resolved = {
  token : string;                          (** never print *)
  entry : Credential_store.entry option;   (** set when it came from the store *)
}

(** [perm] is only for the error text ("publish" / "retire"). *)
let resolve ~registry ~perm =
  let env_token = Option.value (Sys.getenv_opt "FORGE_TOKEN") ~default:"" in
  let ci = ci_detected () in
  let (stored, store_err) =
    match Credential_store.load ~registry with
    | Ok s -> (s, None)
    | Error m -> (None, Some m)
  in
  let (choice, warn) = decide ~have_stored:(stored <> None) ~env_token ~ci in
  if warn then prerr_endline ignored_env_warning;
  match choice, stored with
  | Use_stored, Some e -> Ok { token = e.Credential_store.key; entry = Some e }
  | Use_env, _ -> Ok { token = String.trim env_token; entry = None }
  | _ ->
    (match store_err with
     | Some m when not ci -> Error m
     | _ ->
       Error (Printf.sprintf
                "not logged in to %s. Run `forge login` (in CI, set FORGE_TOKEN \
                 to an API key with the '%s' permission)." registry perm))

(** "YYYY-MM-DD" prefix of a server timestamp, or the whole string. *)
let date_part s = if String.length s >= 10 then String.sub s 0 10 else s

let today_utc () =
  let t = Unix.gmtime (Unix.time ()) in
  Printf.sprintf "%04d-%02d-%02d" (t.Unix.tm_year + 1900) (t.Unix.tm_mon + 1) t.Unix.tm_mday

(** After a 4xx from publish/retire with a stored key: if that key's expiry
    date has passed, say so the way §6.2 asks. *)
let expired_hint (r : resolved) =
  match r.entry with
  | Some e when e.Credential_store.expires_at <> ""
             && date_part e.Credential_store.expires_at <= today_utc () ->
    Some (Printf.sprintf "Your key expired on %s. Run `forge login`."
            (date_part e.Credential_store.expires_at))
  | _ -> None
