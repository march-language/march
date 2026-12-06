(* forge login / logout / credential resolution (forgepm
   specs/2026-12-04-forge-login-key-expiry.md §6, §14.9).

   Fake keys below are built at runtime, never written out as literals, so no
   key-shaped string sits in the source for secret scanners to flag. *)

open March_forge

let fake_key c = "fpm_" ^ String.make 64 c

(* ── Redact ─────────────────────────────────────────────────────────────── *)

let test_redact () =
  let k = fake_key 'a' in
  Alcotest.(check string) "redacted" "x fpm_[redacted] y" (Redact.keys ("x " ^ k ^ " y"));
  Alcotest.(check string) "short prefix untouched" "fpm_abc" (Redact.keys "fpm_abc");
  Alcotest.(check string) "uppercase hex is not key-shaped" ("fpm_" ^ String.make 64 'A')
    (Redact.keys ("fpm_" ^ String.make 64 'A'))

(* ── Credential resolution (§6.2) ───────────────────────────────────────── *)

let choice =
  Alcotest.testable
    (fun fmt c ->
       Format.pp_print_string fmt
         (match c with
          | Forge_auth.Use_stored -> "stored" | Use_env -> "env" | Use_none -> "none"))
    ( = )

let test_decide () =
  let d ~have_stored ~env_token ~ci = Forge_auth.decide ~have_stored ~env_token ~ci in
  let check name (c, w) (ec, ew) =
    Alcotest.check choice (name ^ ": choice") ec c;
    Alcotest.(check bool) (name ^ ": warn") ew w
  in
  check "stored, nothing else" (d ~have_stored:true ~env_token:"" ~ci:false) (Use_stored, false);
  check "stored wins in CI" (d ~have_stored:true ~env_token:"t" ~ci:true) (Use_stored, false);
  check "stored + stray env locally warns" (d ~have_stored:true ~env_token:"t" ~ci:false) (Use_stored, true);
  check "env only in CI" (d ~have_stored:false ~env_token:"t" ~ci:true) (Use_env, false);
  check "env ignored outside CI" (d ~have_stored:false ~env_token:"t" ~ci:false) (Use_none, true);
  check "blank env is no env" (d ~have_stored:false ~env_token:"  " ~ci:true) (Use_none, false);
  check "nothing" (d ~have_stored:false ~env_token:"" ~ci:false) (Use_none, false)

let with_env vars f =
  let saved = List.map (fun (k, _) -> (k, Sys.getenv_opt k)) vars in
  let set k = function Some v -> Unix.putenv k v | None -> Unix.putenv k "" in
  List.iter (fun (k, v) -> set k v) vars;
  Fun.protect ~finally:(fun () -> List.iter (fun (k, v) -> set k v) saved) f

let test_ci_detected () =
  let ci vars = with_env vars Forge_auth.ci_detected in
  Alcotest.(check bool) "unset" false (ci [ ("CI", None); ("GITHUB_ACTIONS", None) ]);
  Alcotest.(check bool) "CI=true" true (ci [ ("CI", Some "true"); ("GITHUB_ACTIONS", None) ]);
  Alcotest.(check bool) "CI=1" true (ci [ ("CI", Some "1"); ("GITHUB_ACTIONS", None) ]);
  Alcotest.(check bool) "CI=TRUE" true (ci [ ("CI", Some "TRUE"); ("GITHUB_ACTIONS", None) ]);
  Alcotest.(check bool) "CI=false" false (ci [ ("CI", Some "false"); ("GITHUB_ACTIONS", None) ]);
  Alcotest.(check bool) "GITHUB_ACTIONS" true (ci [ ("CI", None); ("GITHUB_ACTIONS", Some "true") ])

let test_expired_hint () =
  let e expires_at =
    { Forge_auth.token = "t";
      entry = Some { Credential_store.key = "t"; key_id = "1"; username = "u"; expires_at } }
  in
  Alcotest.(check (option string)) "past"
    (Some "Your key expired on 2001-02-03. Run `forge login`.")
    (Forge_auth.expired_hint (e "2001-02-03 04:05:06+00"));
  Alcotest.(check (option string)) "future" None
    (Forge_auth.expired_hint (e "2999-01-01 00:00:00+00"));
  Alcotest.(check (option string)) "env token" None
    (Forge_auth.expired_hint { Forge_auth.token = "t"; entry = None })

(* ── forge login request rules ──────────────────────────────────────────── *)

let test_login_url () =
  let ok r i = Result.is_ok (Cmd_login.check_login_url ~registry:r ~insecure:i) in
  Alcotest.(check bool) "https" true (ok "https://forgepm.org" false);
  Alcotest.(check bool) "http remote refused even with --insecure" false (ok "http://example.com" true);
  Alcotest.(check bool) "http localhost needs --insecure" false (ok "http://localhost:4000" false);
  Alcotest.(check bool) "http localhost + --insecure" true (ok "http://localhost:4000" true);
  Alcotest.(check bool) "http 127.0.0.1" true (ok "http://127.0.0.1:4000/" true);
  Alcotest.(check bool) "http [::1]" true (ok "http://[::1]:4000" true);
  Alcotest.(check bool) "http x.localhost" true (ok "http://forgepm.localhost" true);
  Alcotest.(check bool) "localhost lookalike" false (ok "http://localhost.evil.com" true);
  Alcotest.(check bool) "userinfo trick" false (ok "http://localhost@evil.com" true);
  Alcotest.(check bool) "no scheme" false (ok "forgepm.org" false)

let test_start_body () =
  let j = Yojson.Safe.from_string (Cmd_login.start_body ~ttl_days:30 ~allow_retire:false) in
  let open Yojson.Safe.Util in
  Alcotest.(check int) "ttl" 30 (j |> member "ttl_days" |> to_int);
  Alcotest.(check (list string)) "publish only by default" [ "publish" ]
    (j |> member "permissions" |> to_list |> List.map to_string);
  Alcotest.(check bool) "names the machine" true
    (String.length (j |> member "key_name" |> to_string) > String.length "forge on ");
  let rj = Yojson.Safe.from_string (Cmd_login.start_body ~ttl_days:7 ~allow_retire:true) in
  Alcotest.(check (list string)) "retire on request" [ "publish"; "retire" ]
    (rj |> member "permissions" |> to_list |> List.map to_string);
  let pb = Cmd_login.poll_body "ab\"c" in
  Alcotest.(check bool) "poll body is one line" false (String.contains pb '\n');
  Alcotest.(check string) "device code survives escaping" "ab\"c"
    (Yojson.Safe.from_string pb |> member "device_code" |> to_string)

let test_parse_start () =
  let body = {|{"device_code":"dc","user_code":"BCDF-GHJK","verification_uri":"https://r/device","verification_uri_complete":"https://r/device?code=BCDF-GHJK","expires_in":600,"interval":5}|} in
  (match Cmd_login.parse_start body with
   | Some st ->
     Alcotest.(check string) "user code" "BCDF-GHJK" st.Cmd_login.user_code;
     Alcotest.(check string) "complete uri" "https://r/device?code=BCDF-GHJK" st.verification_uri_complete;
     Alcotest.(check int) "interval" 5 st.interval;
     Alcotest.(check int) "expires_in" 600 st.expires_in
   | None -> Alcotest.fail "expected a parse");
  (match Cmd_login.parse_start {|{"device_code":"dc","user_code":"X","verification_uri":"u","interval":0}|} with
   | Some st ->
     Alcotest.(check string) "complete falls back to the plain uri" "u" st.verification_uri_complete;
     Alcotest.(check int) "interval floored at 1" 1 st.interval
   | None -> Alcotest.fail "expected a parse");
  Alcotest.(check bool) "missing device_code" true (Cmd_login.parse_start {|{"user_code":"X","verification_uri":"u"}|} = None);
  Alcotest.(check bool) "junk" true (Cmd_login.parse_start "<html>" = None)

let test_error_line_never_shows_key () =
  let k = fake_key 'b' in
  let body = Printf.sprintf {|{"error":"weird","message":"leaked %s here"}|} k in
  let line = Cmd_login.error_line 500 body in
  Alcotest.(check bool) "key scrubbed" false
    (try ignore (Str.search_forward (Str.regexp_string k) line 0); true with Not_found -> false);
  Alcotest.(check string) "access_denied" "the login was denied in the browser"
    (Cmd_login.error_line 400 {|{"error":"access_denied","message":"x"}|});
  Alcotest.(check string) "429" "too many requests; wait a minute and try again"
    (Cmd_login.error_line 429 "")

let test_parse_success () =
  let k = fake_key 'c' in
  let body = Printf.sprintf {|{"key":"%s","username":"chase","id":"42","expires_at":"2027-01-01T00:00:00Z","permissions":["publish"]}|} k in
  (match Cmd_login.parse_success body with
   | Some (key, id, exp, user) ->
     Alcotest.(check bool) "key" true (key = k);
     Alcotest.(check string) "id" "42" id;
     Alcotest.(check string) "exp" "2027-01-01T00:00:00Z" exp;
     Alcotest.(check string) "username" "chase" user
   | None -> Alcotest.fail "expected a parse");
  Alcotest.(check bool) "no key -> None" true (Cmd_login.parse_success {|{"id":"1"}|} = None);
  Alcotest.(check bool) "junk -> None" true (Cmd_login.parse_success "<html>" = None)

(* ── TTY gate (§6.1) ────────────────────────────────────────────────────── *)

let test_no_tty () =
  with_env [ ("FORGE_TEST_TTY_PATH", Some "/nonexistent/forge-test-tty") ] (fun () ->
      Alcotest.(check bool) "missing tty refused" true (Result.is_error (Tty.open_tty ())));
  let f = Filename.temp_file "forge_not_a_tty" "" in
  with_env [ ("FORGE_TEST_TTY_PATH", Some f) ] (fun () ->
      Alcotest.(check bool) "a regular file is not a tty" true (Result.is_error (Tty.open_tty ())));
  Sys.remove f

let test_login_refuses_without_tty () =
  with_env [ ("FORGE_TEST_TTY_PATH", Some "/nonexistent/forge-test-tty") ] (fun () ->
      match Cmd_login.run ~registry:(Some "https://registry.invalid") ~ttl_days:30
              ~allow_retire:false ~insecure:false () with
      | Error m -> Alcotest.(check string) "message" Tty.no_tty_msg m
      | Ok () -> Alcotest.fail "login ran without a tty")

(* ── Credential store ───────────────────────────────────────────────────── *)

let test_entry_json () =
  let e = { Credential_store.key = fake_key 'd'; key_id = "7"; username = "u";
            expires_at = "2027-01-01" } in
  Alcotest.(check bool) "round trip" true
    (Credential_store.entry_of_json (Credential_store.entry_to_json e) = Some e);
  Alcotest.(check bool) "junk" true (Credential_store.entry_of_json "nope" = None);
  Alcotest.(check bool) "no key" true (Credential_store.entry_of_json {|{"id":"1"}|} = None);
  Alcotest.(check string) "hint" "…dddd" (Credential_store.key_hint e.key);
  Alcotest.(check string) "service ignores trailing slash"
    (Credential_store.service_for "https://x.org") (Credential_store.service_for "https://x.org/")

(* Real Keychain / libsecret round trip under a throwaway registry name. On a
   headless machine with no usable store this is skipped, not failed. *)
let test_store_round_trip () =
  let registry = Printf.sprintf "https://forge-test-%d-%d.invalid" (Unix.getpid ()) (Random.bits ()) in
  let e = { Credential_store.key = fake_key 'e'; key_id = "99"; username = "tester";
            expires_at = "2027-01-01 00:00:00+00" } in
  match Credential_store.save ~registry e with
  | Error m -> Printf.printf "  (skipped: credential store unavailable: %s)\n%!" m
  | Ok () ->
    Fun.protect ~finally:(fun () -> ignore (Credential_store.delete ~registry))
      (fun () ->
         Alcotest.(check bool) "load = saved" true (Credential_store.load ~registry = Ok (Some e));
         let e2 = { e with key = fake_key 'f'; key_id = "100" } in
         Alcotest.(check bool) "save replaces" true (Credential_store.save ~registry e2 = Ok ());
         Alcotest.(check bool) "load = replaced" true (Credential_store.load ~registry = Ok (Some e2));
         Alcotest.(check bool) "delete" true (Credential_store.delete ~registry = Ok ());
         Alcotest.(check bool) "gone" true (Credential_store.load ~registry = Ok None);
         Alcotest.(check bool) "delete again is fine" true (Credential_store.delete ~registry = Ok ()))

let () =
  Random.self_init ();
  Alcotest.run "forge_login"
    [ ("redact", [ Alcotest.test_case "keys" `Quick test_redact ]);
      ("resolution",
       [ Alcotest.test_case "decide" `Quick test_decide;
         Alcotest.test_case "ci_detected" `Quick test_ci_detected;
         Alcotest.test_case "expired hint" `Quick test_expired_hint ]);
      ("login",
       [ Alcotest.test_case "url rules" `Quick test_login_url;
         Alcotest.test_case "request bodies" `Quick test_start_body;
         Alcotest.test_case "parse start" `Quick test_parse_start;
         Alcotest.test_case "error line" `Quick test_error_line_never_shows_key;
         Alcotest.test_case "parse success" `Quick test_parse_success;
         Alcotest.test_case "no tty" `Quick test_no_tty;
         Alcotest.test_case "login refuses without tty" `Quick test_login_refuses_without_tty ]);
      ("credential store",
       [ Alcotest.test_case "entry json" `Quick test_entry_json;
         Alcotest.test_case "round trip" `Quick test_store_round_trip ]) ]
