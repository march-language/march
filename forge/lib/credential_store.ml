(** OS credential store for registry API keys (`forge login`, forgepm
    specs/2026-12-04-forge-login-key-expiry.md §14.3).

    - macOS: the login Keychain via keychain_stubs.c. The item's ACL trusts only
      the forge binary that wrote it, so any other reader (an agent running
      `security find-generic-password -w`, say) gets a macOS allow/deny prompt.
    - Linux: libsecret through `secret-tool`, with the secret on stdin (`store`)
      or stdout (`lookup`) of a pipe, never in argv or the environment.
    - Anything else: unsupported. Use FORGE_TOKEN in CI.

    There is no file fallback: an agent can read any file, so a key file is
    exactly what §14 rules out.

    One entry per registry URL. Its secret is a small JSON object holding the
    key plus what `forge logout` and the expiry message need. Nothing here
    ever prints the key; callers must not either. *)

type entry = {
  key : string;         (** raw API key; never print *)
  key_id : string;      (** server id, for DELETE /api/v1/keys/:id *)
  username : string;
  expires_at : string;  (** ISO-8601 from the server *)
}

external kc_supported : unit -> bool = "forge_keychain_supported"
external kc_set : string -> string -> string -> string -> int = "forge_keychain_set"
external kc_get : string -> string -> int * string = "forge_keychain_get"
external kc_delete : string -> string -> int = "forge_keychain_delete"
external kc_error_message : int -> string = "forge_keychain_error_message"

let err_item_not_found = -25300

(** Keychain service / secret-tool attribute value for a registry. Trailing
    slashes are dropped so `https://x/` and `https://x` are one entry. *)
let service_for registry =
  let r = String.trim registry in
  let rec strip s =
    if String.length s > 0 && s.[String.length s - 1] = '/' then
      strip (String.sub s 0 (String.length s - 1))
    else s
  in
  "forge registry " ^ strip r

let account = "api-key"

let entry_to_json e =
  Yojson.Safe.to_string
    (`Assoc [ ("key", `String e.key); ("id", `String e.key_id);
              ("username", `String e.username); ("expires_at", `String e.expires_at) ])

let entry_of_json s =
  match Yojson.Safe.from_string s with
  | `Assoc kv ->
    let str k = match List.assoc_opt k kv with Some (`String v) -> v | _ -> "" in
    if str "key" = "" then None
    else Some { key = str "key"; key_id = str "id"; username = str "username";
                expires_at = str "expires_at" }
  | _ -> None
  | exception Yojson.Json_error _ -> None

(** Last four characters only (§14.4: errors may show key_id and the last 4). *)
let key_hint key =
  let n = String.length key in
  if n <= 4 then "****" else "…" ^ String.sub key (n - 4) 4

(* ── secret-tool (Linux) ─────────────────────────────────────────────────── *)

let secret_tool_path () =
  List.find_opt Sys.file_exists
    [ "/usr/bin/secret-tool"; "/usr/local/bin/secret-tool"; "/bin/secret-tool" ]

(** Run secret-tool with [args], writing [input] to its stdin and returning
    (exit code, stdout). stderr passes through (it never holds the secret). *)
let run_secret_tool exe args ~input =
  let (in_r, in_w) = Unix.pipe ~cloexec:true () in
  let (out_r, out_w) = Unix.pipe ~cloexec:true () in
  let pid =
    Unix.create_process exe (Array.of_list (exe :: args)) in_r out_w Unix.stderr
  in
  Unix.close in_r;
  Unix.close out_w;
  (* Inputs are small (well under the pipe buffer), so write-then-read can't
     deadlock against the child's stdout. *)
  let oc = Unix.out_channel_of_descr in_w in
  (* A child that exits without reading would otherwise SIGPIPE us. *)
  let prev_pipe = Sys.signal Sys.sigpipe Sys.Signal_ignore in
  (try output_string oc input; close_out oc with Sys_error _ -> ());
  Sys.set_signal Sys.sigpipe prev_pipe;
  let ic = Unix.in_channel_of_descr out_r in
  let buf = Buffer.create 256 in
  (try
     while true do Buffer.add_channel buf ic 1 done
   with End_of_file -> ());
  close_in ic;
  let (_, status) = Unix.waitpid [] pid in
  let code = match status with Unix.WEXITED n -> n | _ -> 255 in
  (code, Buffer.contents buf)

let st_attrs registry = [ "service"; service_for registry; "account"; account ]

(* ── Public API ──────────────────────────────────────────────────────────── *)

let backend_name () =
  if kc_supported () then "macOS Keychain"
  else match secret_tool_path () with
    | Some _ -> "libsecret (secret-tool)"
    | None -> "none"

let unsupported_msg =
  "no OS credential store available: forge stores keys only in the macOS \
   Keychain or libsecret (install `secret-tool`, e.g. the libsecret-tools \
   package). In CI, set FORGE_TOKEN instead."

let save ~registry e =
  let secret = entry_to_json e in
  let label = "forge: " ^ registry in
  if kc_supported () then begin
    let st = kc_set (service_for registry) account label secret in
    if st = 0 then Ok ()
    else Error ("could not save to the Keychain: " ^ kc_error_message st)
  end else
    match secret_tool_path () with
    | None -> Error unsupported_msg
    | Some exe ->
      let (code, _) =
        run_secret_tool exe ([ "store"; "--label=" ^ label ] @ st_attrs registry)
          ~input:secret
      in
      if code = 0 then Ok ()
      else Error (Printf.sprintf "secret-tool store failed (exit %d)" code)

(** [Ok None] when there is simply no entry for [registry]. *)
let load ~registry =
  if kc_supported () then begin
    let (st, secret) = kc_get (service_for registry) account in
    if st = 0 then
      (match entry_of_json secret with
       | Some e -> Ok (Some e)
       | None -> Error "the Keychain entry for this registry is unreadable; run `forge logout` then `forge login`")
    else if st = err_item_not_found then Ok None
    else Error ("could not read the Keychain: " ^ kc_error_message st)
  end else
    match secret_tool_path () with
    | None -> Error unsupported_msg
    | Some exe ->
      let (code, out) = run_secret_tool exe ("lookup" :: st_attrs registry) ~input:"" in
      if code = 0 && String.trim out <> "" then
        (match entry_of_json (String.trim out) with
         | Some e -> Ok (Some e)
         | None -> Error "the libsecret entry for this registry is unreadable; run `forge logout` then `forge login`")
      else Ok None

(** Removing an entry that isn't there is not an error. *)
let delete ~registry =
  if kc_supported () then begin
    let st = kc_delete (service_for registry) account in
    if st = 0 || st = err_item_not_found then Ok ()
    else Error ("could not remove the Keychain entry: " ^ kc_error_message st)
  end else
    match secret_tool_path () with
    | None -> Error unsupported_msg
    | Some exe ->
      let (code, _) = run_secret_tool exe ("clear" :: st_attrs registry) ~input:"" in
      if code = 0 then Ok ()
      else Error (Printf.sprintf "secret-tool clear failed (exit %d)" code)
