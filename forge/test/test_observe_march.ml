(* `forge observe REQUEST`, `forge top`, `forge status` and `forge diagnose`:
   the March program (forge/march/cmd_observe.march) against forge's OCaml
   code.

   A child of this process plays the node: it listens on two sockets and
   answers the n-th request with the n-th reply of the case.  Each case runs
   with FORGE_MARCH_BIN=off and with the program, and everything has to be the
   same: what is printed, the exit status, the file `--dump` writes, and the
   requests the node was sent.  A stand-in `ssh` makes the tunnel, as a symbolic
   link to the node's socket, and notes how it was called. *)

module J = Yojson.Safe

let ( / ) = Filename.concat
let q = Filename.quote
let read p = try In_channel.with_open_bin p In_channel.input_all with Sys_error _ -> ""
let write p s = Out_channel.with_open_bin p (fun oc -> output_string oc s)
let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false

let resolve var =
  match Sys.getenv_opt var with
  | Some b when Sys.file_exists b -> if Filename.is_relative b then Sys.getcwd () / b else b
  | _ -> Alcotest.failf "%s names no file" var

(* ── The node ─────────────────────────────────────────────────────────── *)

(* A socket's path has room for about 100 bytes. *)
let dir = lazy (
  let d = Printf.sprintf "/tmp/forge_observe_%d" (Unix.getpid ()) in
  List.iter (fun x -> Unix.mkdir (d ^ x) 0o755) [ ""; "/bin"; "/r"; "/p"; "/empty"; "/nosection"; "/topo" ];
  write (d / "bin/ssh") (Printf.sprintf
    "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in /tmp/march_*:*) from=\"${a%%%%:*}\"; to=\"${a#*:}\";; esac; h=\"$a\"; done\n\
     echo \"$@\" | sed 's|/tmp/march_[a-z]*_[0-9_]*.sock|LOCAL|' >> %s/ssh.log\necho \"$from\" >> %s/tunnels\ncase \"$h\" in *down*) exit 255;; esac\nln -s \"$to\" \"$from\"\nexec sleep 60\n" d d);
  Unix.chmod (d / "bin/ssh") 0o755;
  let host name ssh sock = Printf.sprintf "[[hot-reload.env]]\nname = \"%s\"\nssh_host = \"%s\"\nsocket = \"%s\"\n" name ssh sock in
  let app = "[project]\nname = \"p\"\nversion = \"0.1.0\"\ntype = \"app\"\n" in
  write (d / "p/forge.toml") (app ^ host "prod" "a@one" (d / "a") ^ host "prod" "b@two" (d / "b") ^ host "far" "x@down" (d / "a"));
  write (d / "nosection/forge.toml") app;
  write (d / "topo/forge.toml") (app ^ host "prod" "a@one" (d / "a"));
  write (d / "topo/topology.toml") "[pool.back]\nreplicas = 1\n";
  d)

(* Replies are in r/0, r/1, ...; the number of the next one is in `next`. *)
let serve d sockets =
  while true do
    let ready, _, _ = Unix.select sockets [] [] (-1.) in
    List.iter (fun s ->
        let c, _ = Unix.accept s in
        (try
           Unix.setsockopt_float c Unix.SO_RCVTIMEO 5.;
           let ic = Unix.in_channel_of_descr (Unix.dup c) in
           let line = input_line ic in
           close_in ic;
           let n = int_of_string (read (d / "next")) in
           Out_channel.with_open_gen [ Open_append; Open_creat ] 0o644 (d / "requests") (fun oc -> output_string oc (line ^ "\n"));
           write (d / "next") (string_of_int (n + 1));
           let reply = read (d / "r" / string_of_int n) in
           (* In pieces: an answer does not arrive whole. *)
           let rec send off =
             if off < String.length reply then begin
               let n = Unix.write_substring c reply off (min 3000 (String.length reply - off)) in
               if off + n < String.length reply && reply.[off + n - 1] = '\n' then Unix.sleepf 0.1;
               send (off + n)
             end in
           send 0
         with _ -> ());
        Unix.close c) ready
  done

let node = lazy (
  let d = Lazy.force dir in
  let sockets = List.map (fun n ->
      let s = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
      Unix.bind s (Unix.ADDR_UNIX (d / n)); Unix.listen s 8; s) [ "a.observe"; "b.observe" ] in
  let pid = match Unix.fork () with
    | 0 -> ignore (Sys.signal Sys.sigpipe Sys.Signal_ignore); (try serve d sockets with _ -> ()); Unix._exit 0
    | pid -> pid in
  at_exit (fun () ->
      if Sys.file_exists d then begin
        (try Unix.kill pid Sys.sigkill; ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ());
        ignore (Sys.command ("rm -rf " ^ q d))
      end);
  d)

(* The signature, back from base64. *)
module Base64_of = struct
  let digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  let bytes s =
    if String.length s mod 4 <> 0 then None
    else match List.map (fun c -> if c = '=' then 0 else String.index digits c) (List.of_seq (String.to_seq s)) with
      | exception Not_found -> None
      | ds ->
        let b = Buffer.create 66 in
        let rec go = function
          | w :: x :: y :: z :: rest ->
            let n = (((((w lsl 6) lor x) lsl 6) lor y) lsl 6) lor z in
            List.iter (fun k -> Buffer.add_char b (Char.chr ((n lsr k) land 255))) [ 16; 8; 0 ]; go rest
          | _ -> () in
        go ds;
        Some (Bytes.sub (Buffer.to_bytes b) 0 64)
end

(* A signed request: the signature has to cover the line, the nonce be new and
   the time be half a minute away.  Then those three go, so that what is left
   can be compared. *)
let key = lazy (March_ed25519.Ed25519.keygen ())
let nonces = Hashtbl.create 64

let unsigned lines =
  let one l = match String.split_on_char ' ' l with
    | verb :: signature :: nonce :: boot :: until :: fields when String.starts_with ~prefix:"nonce:" nonce ->
      let fail m = Alcotest.failf "%s: %s" m l in
      let signed = String.concat " " (verb :: nonce :: boot :: until :: fields) in
      (match Base64_of.bytes signature with
       | Some b when March_ed25519.Ed25519.verify (Bytes.of_string signed) b (fst (Lazy.force key)) -> ()
       | _ -> fail "the signature does not cover the request");
      if not (Str.string_match (Str.regexp "^nonce:[0-9a-f]+$") nonce 0) || String.length nonce <> 38 then fail "not 16 bytes in hex";
      if Hashtbl.mem nonces nonce then fail "a nonce was used before";
      Hashtbl.add nonces nonce ();
      let left = Scanf.sscanf until "not_after_ms:%f" Fun.id -. Unix.gettimeofday () *. 1000. in
      if left > 30_000. || left < 15_000. then fail (Printf.sprintf "valid for %.0f ms" left);
      String.concat " " (verb :: "SIGNATURE" :: "nonce" :: boot :: "until" :: fields)
    | _ -> l in
  String.concat "\n" (List.map one (String.split_on_char '\n' lines))

(* ── One run ──────────────────────────────────────────────────────────── *)

type outcome = { status : int; out : string; err : string; requests : string; ssh : string; dump : string }

let replies d rs =
  Array.iter (fun f -> Sys.remove (d / "r" / f)) (Sys.readdir (d / "r"));
  List.iteri (fun i r -> write (d / "r" / string_of_int i) r) rs

let run d ~bin ~cwd args =
  List.iter (fun f -> try Sys.remove (d / f) with Sys_error _ -> ()) [ "requests"; "ssh.log"; "dump.json" ];
  write (d / "next") "0";
  let status = Sys.command (Printf.sprintf "cd %s && env HOME=%s FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s PATH=%s/bin:\"$PATH\" %s %s > %s/out 2> %s/err"
                              (q (d / cwd)) (q d) (q bin) (q d) (q (resolve "MARCH_TEST_FORGE_BIN")) args (q d) (q d)) in
  { status; out = read (d / "out"); err = read (d / "err"); requests = unsigned (read (d / "requests")); ssh = read (d / "ssh.log"); dump = read (d / "dump.json") }

let trace = Str.regexp "^forge: running .*\n"

(* Both versions, and that they agree.  [clean]: what is allowed to differ. *)
let same ?(cwd = "empty") ?(clean = Fun.id) ?(answered = true) what rs args =
  let d = Lazy.force node in
  let args = Str.global_replace (Str.regexp_string "SOCK") ("--socket " ^ q (d / "a.observe")) args in
  let args = Str.global_replace (Str.regexp_string "DUMP") ("--dump " ^ q (d / "dump.json")) args in
  replies d rs;
  let old = run d ~bin:"off" ~cwd args in
  let now = run d ~bin:(resolve "MARCH_TEST_FORGE_MARCH_BIN") ~cwd args in
  let what = what ^ " (forge " ^ args ^ ")" in
  let text part = Alcotest.(check string) (what ^ ": " ^ part) in
  text "stdout" (clean old.out) (clean now.out);
  text "stderr" (clean old.err) (clean (Str.global_replace trace "" now.err));
  Alcotest.(check int) (what ^ ": the status") old.status now.status;
  text "the requests" old.requests now.requests;
  text "ssh" old.ssh now.ssh;
  text "the dump" old.dump now.dump;
  if answered && not (has "forge: running" now.err) then Alcotest.failf "%s: the March program did not run" what;
  old

let wants what subs text = List.iter (fun s -> if not (has s text) then Alcotest.failf "%s: no %S in\n%s" what s text) subs

(* ── Replies ──────────────────────────────────────────────────────────── *)

let envelope ?(at = 1_700_000_000_000) ?(node = "web@1") data : J.t =
  `Assoc [ ("proto", `String "march.observe/1"); ("node", `String node); ("at_ms", `Int at); ("took_us", `Int 120); ("truncated", `Bool false); ("data", data) ]
let line j = J.to_string j ^ "\n"
let hello = line (envelope (`Assoc [ ("boot", `String "b1"); ("n", `Int 1) ]))

let test_errors () =
  let bad what reply words = wants what words (same what [ reply ] "observe SOCK").err in
  (* The parsers' own words follow, on one line or two. *)
  let first_words = Str.regexp "\\(malformed reply: \\)\\(.\\|\n\\)*" in
  wants "not JSON" [ "error: observe: malformed reply: " ]
    (same ~clean:(Str.global_replace first_words "\\1") "not JSON" [ "{\"proto\" 3}\n" ] "observe SOCK").err;
  bad "an error code" "{\"proto\":\"march.observe/1\",\"error\":\"busy\"}\n" [ "error: observe: busy\n" ];
  bad "an error that is no text" "{\"proto\":\"march.observe/1\",\"error\":3}\n" [ "malformed error field" ];
  bad "another protocol" "{\"proto\":\"march.observe/2\"}\n" [ "unsupported protocol march.observe/2" ];
  bad "no protocol" "{}\n" [ "no protocol field" ];
  bad "a list" "[1]\n" [ "not a JSON object" ];
  bad "no answer" "" [ "error: connection closed" ];
  bad "half an answer" "{\"proto\":" [ "error: connection closed" ];
  ignore (same "empty lines first" [ "\n\n" ^ hello ] "observe SOCK --json");
  ignore (same "a first piece of empty lines" [ String.make 3000 '\n' ^ hello ] "observe SOCK --json");
  let gone = "--socket /tmp/no_such_dir/s" in
  List.iter (fun cmd -> wants cmd [ "connect: No such file or directory" ] (let o = same cmd [] (cmd ^ " " ^ gone) in o.err ^ o.out))
    [ "observe"; "status"; "status --json"; "top"; "top --once"; "diagnose" ];
  wants "both" [ "give a request or --section, not both" ] (same "both" [] "observe SOCK ACTORS --section mem").err;
  List.iter (fun cmd ->
      ignore (same (cmd ^ ", no project") [] cmd);
      ignore (same ~cwd:"nosection" (cmd ^ ", no section") [] cmd);
      wants cmd [ "no [[hot-reload.env]] named nope" ] (same ~cwd:"p" (cmd ^ ", no such host") [] (cmd ^ " --env nope")).err)
    [ "observe HELLO"; "top"; "status"; "diagnose" ]

let test_requests () =
  let sent what rs args want = Alcotest.(check string) (what ^ ": sent") want (same what rs args).requests in
  sent "the default" [ hello ] "observe SOCK" "SNAPSHOT\n";
  sent "sections" [ hello ] "observe SOCK --json --section mem --section sched" "SNAPSHOT mem,sched\n";
  sent "words" [ hello ] "observe SOCK --json actors Mbox 20" "ACTORS Mbox 20\n";
  (* Two snapshots each; a counter's window is in the request. *)
  let top = line (envelope (`Assoc [ ("top", `List []) ])) in
  let frames = same "top until the node is gone" [ top; hello; top; hello ] "top SOCK --sort slices --window 7 -n 3" in
  Alcotest.(check string) "top: sent" "TOP slices 3 7\nSNAPSHOT mem,sched,crashes,actors\nTOP slices 3 7\nSNAPSHOT mem,sched,crashes,actors\nTOP slices 3 7\n" frames.requests;
  wants "top" [ "\027[H\027[2Jweb@1  actors 0"; "sorted by slices over 7 ms"; "SLICES" ] frames.out;
  sent "top once a second" [ top; hello ] "top SOCK" "TOP mbox 20\nSNAPSHOT mem,sched,crashes,actors\nTOP mbox 20\n";
  let d = same "diagnose, and keep what it saw" [ hello; hello ] "diagnose SOCK --window 1 DUMP" in
  wants "the dump" [ "{\"before\":{\"proto\":"; ",\"after\":{\"proto\":" ] d.dump

let test_signed () =
  Alcotest.(check bool) "a public key that is not base64" true (March_ed25519.Ed25519.pk_of_base64 (String.make 43 '!' ^ "=") = None);
  let d = Lazy.force node in
  let secret = d / ".march/ed25519_secret.key" in
  wants "no key" [ "no secret key at "; "run: forge hot-reload keygen" ] (same "no key" [] "observe SOCK --state 3").err;
  (try Unix.mkdir (d / ".march") 0o700 with Unix.Unix_error _ -> ());
  List.iter (fun (text, want) -> write secret text; wants text [ want ] (same "a bad key" [] "observe SOCK --state 3").err)
    [ ("", "too short"); ("AAA!\n", "corrupt"); ("!!!!\n", "corrupt"); ("-AAA\n", "corrupt"); ("AAAAA\n", "corrupt"); ("AAAA\n", "too short"); ("AAAA\nBBBB\n", "too short") ];
  write secret ("  " ^ March_ed25519.Ed25519.pk_to_base64 (snd (Lazy.force key)) ^ " \nmore\n");
  let sent args want =
    let o = same args [ hello; hello ] ("observe SOCK --json " ^ args) in
    Alcotest.(check string) args ("HELLO\n" ^ want ^ "\n") (Str.global_replace (Str.regexp " SIGNATURE nonce boot:b1 until") "" o.requests) in
  sent "--state 42" "STATE pid:42 timeout_ms:1000";
  sent "--state 42 --timeout-ms 8000" "STATE pid:42 timeout_ms:8000";
  sent "--crashes-full" "CRASHES_FULL";
  sent "--crashes-full -n 7" "CRASHES_FULL n:7";
  sent "--trace-start App.a,App.b --max-events 9" "TRACE_START count:9 fn:App.a,App.b";
  sent "--trace-start - --rate 10/2 --events sent,exited --pids 4,5" "TRACE_START rate:10 per_s:2 events:sent,exited pids:4,5";
  sent "--trace-start App.a --max-events 65536 --events dropped --pids 1,2,3,4,5,6,7,8" "TRACE_START count:65536 fn:App.a events:dropped pids:1,2,3,4,5,6,7,8";
  sent "--trace-drain 3" "TRACE_DRAIN session:3";
  sent "--trace-drain 3 -n 50" "TRACE_DRAIN session:3 max:50";
  sent "--trace-stop 3" "TRACE_STOP session:3";
  let refused args want =
    let o = same args [] ("observe SOCK " ^ args) in
    wants args [ want ] o.err;
    Alcotest.(check string) (args ^ ": nothing was sent") "" o.requests in
  refused "--state 1 --timeout-ms 8001" "--timeout-ms must be between 0 and 8000";
  refused "--state 1 --timeout-ms=-1" "--timeout-ms must be between 0 and 8000";
  refused "--state 1 ACTORS" "give a debug flag alone";
  refused "--state 1 --section mem" "give a debug flag alone";
  refused "--trace-start f --max-events 5 --events sent" "--events needs --pids";
  refused "--trace-start f --max-events 5 --pids 1" "--pids needs --events";
  refused "--trace-start f --max-events 5 --events sent --pids 1,2,3,4,5,6,7,8,9" "1 to 8";
  refused "--trace-start f --max-events 5 --events sent --pids=-1" "non-negative";
  refused "--trace-start f --max-events 5 --events sent,lost --pids 1" "at most once";
  refused "--trace-start f --max-events 5 --events sent,sent --pids 1" "at most once";
  refused "--trace-start - --max-events 5" "needs boundary function names";
  refused "--trace-start f --max-events 0" "between 1 and 65536";
  refused "--trace-start f --max-events 65537" "between 1 and 65536";
  refused "--trace-start f --rate 100001/1" "1..100000";
  refused "--trace-start f --rate 1/3601" "1..3600";
  let codes = [ "signing_not_configured"; "bad_signature"; "expired"; "not_after_too_far"; "policy"; "replay"; "wrong_boot"; "limit_required"; "limit_out_of_range";
                "unknown_function"; "too_many_sessions"; "not_found"; "busy"; "debug: policy" ] in
  List.iter (fun c -> ignore (same c [ hello; Printf.sprintf "{\"proto\":\"march.observe/1\",\"error\":\"%s\"}\n" c ] "observe SOCK --trace-stop 1")) codes;
  (* Only a signed request explains a code. *)
  ignore (same "a plain request" [ "{\"proto\":\"march.observe/1\",\"error\":\"policy\"}\n" ] "observe SOCK");
  wants "no boot id" [ "gave no boot id" ] (same "no boot id" [ line (envelope (`Assoc [ ("boot", `String "") ])) ] "observe SOCK --state 1").err;
  ignore (same "HELLO is refused" [ "{\"proto\":\"march.observe/1\",\"error\":\"busy\"}\n" ] "observe SOCK --state 1");
  (* Each host has a boot id of its own. *)
  let boot b = line (envelope (`Assoc [ ("boot", `String b) ])) in
  let o = same ~cwd:"p" "two hosts" [ boot "x1"; hello; boot "x2"; "{\"proto\":\"march.observe/1\",\"error\":\"replay\"}\n" ] "observe --env prod --state 1" in
  wants "two hosts" [ "boot:x1"; "boot:x2" ] o.requests;
  wants "two hosts" [ "error: prod: observe: replay (the node has already seen" ] o.err

(* Hosts of forge.toml, over ssh: `prod` is two of them, and `far` cannot be
   reached. *)
let test_hosts () =
  let both = [ hello; hello ] in
  let o = same ~cwd:"p" "two hosts" both "observe hello --env prod" in
  Alcotest.(check string) "how ssh was called"
    (let d = Lazy.force dir in
     String.concat "" (List.map (fun (s, h) -> Printf.sprintf "-N -o StrictHostKeyChecking=no -o ExitOnForwardFailure=yes -L LOCAL:%s/%s.observe %s\n" d s h) [ ("a", "a@one"); ("b", "b@two") ]))
    o.ssh;
  wants "one fails" [ "error: prod: observe: busy\n" ] (same ~cwd:"p" "one fails" [ hello; "{\"proto\":\"march.observe/1\",\"error\":\"busy\"}\n" ] "observe --env prod --json hello").err;
  wants "status" [ "prod: actors 0"; "prod: observe unavailable (connection closed)" ] (same ~cwd:"p" "status" [ hello ] "status --env prod").out;
  ignore (same ~cwd:"p" "status as JSON" both "status --env prod --json");
  ignore (same ~cwd:"p" "top takes the first" [ line (envelope (`Assoc [])); hello ] "top --once --env prod");
  Alcotest.(check int) "the worst of the hosts" 3 (same ~cwd:"p" "diagnose" [ hello; hello; hello ] "diagnose --env prod --window 1").status;
  wants "far" [ "tunnel socket not appearing after 5s"; "connect: No such file or directory" ] (same ~cwd:"p" "no tunnel" [] "observe --env far").err;
  let made = List.filter (( <> ) "") (String.split_on_char '\n' (read (Lazy.force dir / "tunnels"))) in
  if List.length made < 20 then Alcotest.failf "only %d tunnels were made" (List.length made);
  Alcotest.(check (list string)) "no socket is left behind" [] (List.filter (fun f -> match Unix.lstat f with _ -> true | exception Unix.Unix_error _ -> false) made);
  (* More of `status` with a topology: test_topology_status_march.ml. *)
  ignore (same ~cwd:"topo" "a topology" [] "status")

let test_fixtures () =
  let fixtures = resolve "MARCH_TEST_DIAGNOSE_DIR" in
  let files = List.filter (fun f -> Filename.check_suffix f ".json") (List.sort compare (Array.to_list (Sys.readdir fixtures))) in
  if List.length files < 10 then Alcotest.failf "only %d fixtures in %s" (List.length files) fixtures;
  let proto = function
    | `Assoc kv when not (List.mem_assoc "proto" kv) -> `Assoc (("proto", `String "march.observe/1") :: kv)
    | j -> j in
  List.iter (fun f ->
      let pair = J.from_file (fixtures / f) in
      let rs = List.map (fun k -> line (proto (J.Util.member k pair))) [ "before"; "after" ] in
      ignore (same f rs "diagnose SOCK --window 1");
      ignore (same f [ List.nth rs 1 ] "status SOCK");
      ignore (same f [ List.nth rs 1 ] "observe SOCK")) files

(* ── Random nodes ─────────────────────────────────────────────────────── *)

(* Small numbers near every threshold, and fields that are missing, null or of
   another kind: an older node, or a newer one. *)
let random_node st =
  let i n = Random.State.int st n in
  let pick a = a.(i (Array.length a)) in
  let odd v : J.t = match i 40 with 0 -> `Null | 1 -> `String "x" | 2 -> `Float 7.75 | 3 -> `List [] | 4 -> `Intlit "18446744073709551615" | _ -> v in
  let obj fields : J.t = `Assoc (List.filter (fun _ -> i 40 > 0) fields) in
  let name () = pick [| "db"; "a_rather_long_actor_name_indeed"; "caf\xc3\xa9"; "say \"hi\""; "" |] in
  let many n f : J.t = `List (List.init n f) in
  let pids = 1 + i 7 in
  let parent = pick [| `Null; `Int 2; `Int 901 |] in
  let limit = pick [| 0; 10; 12 |] and policy = pick [| "drop_new"; "drop_old"; "block" |] in
  let calm = i 2 = 0 in
  let schedulers = i 4 and epoch = i 5 and objects = pick [| 900; 1000; 5000 |] in
  let snapshot second =
    let actor k =
      obj [ ("pid", `Int (k + 1)); ("names", `List (List.init (i 3) (fun _ -> odd (`String (name ()))))); ("type", odd (`String (pick [| "Worker"; "SupervisorOfManyThings" |])));
            ("status", `String "ready"); ("mbox", odd (`Int (if calm then i 3 else if second then i 90 else i 12))); ("held", `Int (i 2)); ("mbox_limit", `Int limit); ("mbox_policy", `String policy);
            ("stack_bytes", `Int (i 100000)); ("value", odd (`Int (i 1000))); ("crashes", `Int (i 3)); ("child_crashes", `Int (i 3)); ("children", `Int (i 9));
            ("link", odd (`String (pick [| "supervised"; "spawned"; "none" |]))); ("parent", parent); ("parent_type", `String (pick [| ""; "Top"; "TheSupervisorWithALongName" |]));
            ("spawned_by", `Int 4); ("supervisor", if i 2 = 0 then `Null else obj [ ("strategy", `String "one_for_one"); ("restarts_held", `Int (i 4)); ("max_restarts", `Int 3); ("window_secs", `Int 5) ]) ] in
    let at = 1_700_000_000_000 + if second then pick [| 0; 1000; 1000; 1003; 777 |] else 0 in
    let data = obj [
        ("mem", obj [ ("actors", `Int (pick [| 20; 20; 21; 22 |])); ("queued_messages", `Int (pick [| 5; 40; 100; 120 |])); ("rss_bytes", odd (`Int (i 400_000_000)));
                      ("live_objects", odd (`Int (if second then Int.div (objects * (100 + i 25)) 100 else objects))) ]);
        ("sched", obj [ ("runq", `Int (i 3)); ("msgs_dropped", `Int (i 4)); ("lifetime_utilisation", odd (`Float (pick [| Random.State.float st 1.; 0.125; 0.005; 0.0006; 1.0 |])));
                        ("threads", many schedulers (fun k -> obj [ ("id", `Int k); ("idle_ms", `Int (5000 + if second then pick [| 0; 49; 50; 51; 199; 200; 800; 801; 990; 1200; -3 |] else 0)) ])) ]);
        ("crashes", obj [ ("total", `Int (i 12)); ("crashes", many (i 12) (fun _ ->
             obj [ ("at_ms", `Int (at - pick [| 10; 59_999; 60_000; 60_001; 3_600_000; 3_600_001 |])); ("supervisor", pick [| `Null; `Int 3; `Int 3; `Int 8 |]) ])) ]);
        ("epochs", obj [ ("current", `Int epoch); ("pins", many (i 4) (fun k -> obj [ ("epoch", `Int k); ("pins", `Int (i 3)); ("draining", `Bool (i 4 = 0)) ])) ]);
        ("actors", obj [ ("total", `Int (pids + i 2)); ("shown", `Int pids); ("actors", many pids actor) ]);
        ("top", many (i 5) actor) ] in
    line (envelope ~at ~node:(pick [| "web@1"; "web@1"; "" |]) data) in
  let first = snapshot false in
  (first, snapshot true)

let findings = [ "mailbox.growth"; "mailbox.over_limit"; "sched.saturated"; "sched.idle_imbalance"; "crash.loop"; "rc.climb"; "epoch.stuck"; "epoch.old_units" ]

let test_random () =
  let seen = Hashtbl.create 16 in
  let note k = Hashtbl.replace seen k (1 + Option.value ~default:0 (Hashtbl.find_opt seen k)) in
  for seed = 1 to 120 do
    let first, second = random_node (Random.State.make [| seed |]) in
    let what = Printf.sprintf "random node %d" seed in
    let o = same what [ first; second ] ("diagnose SOCK --window 1" ^ if seed mod 3 = 0 then " --json" else " DUMP") in
    note (Printf.sprintf "exit %d" o.status);
    List.iter (fun id -> if has ("\"id\": \"" ^ id ^ "\"") o.out || has ("\"id\":\"" ^ id ^ "\"") o.out then note id) findings;
    ignore (same what [ second ] (if seed mod 2 = 0 then "status SOCK" else "status SOCK --json"));
    ignore (same what [ second; first ] (Printf.sprintf "top --once SOCK --sort %s" [| "mbox"; "msgs_in" |].(seed mod 2)));
    if seed mod 4 = 0 then ignore (same what [ second ] "observe SOCK")
  done;
  List.iter (fun k ->
      let n = Option.value ~default:0 (Hashtbl.find_opt seen k) in
      if n < 5 then Alcotest.failf "the random nodes gave %s only %d times" k n) ("exit 0" :: "exit 1" :: "exit 2" :: findings)

(* ── Numbers and layout, without a command in between ─────────────────── *)

let test_numbers () =
  let st = Random.State.make [| 7 |] in
  let i n = Random.State.int st n in
  let number _ : J.t = match i 9 with
    | 0 -> `Float (float_of_int (i 10000) /. 10000.) | 1 -> `Float (Random.State.float st 1.) | 2 -> `Float (-. float_of_int (i 100000) /. 64.)
    | 3 -> `Float (ldexp 1. (i 200 - 100)) | 4 -> `Float (float_of_int (i 1000000) *. 1e12) | 5 -> `Int (i 1000) | 6 -> `Int max_int | 7 -> `Int min_int
    | _ -> `Intlit "18446744073709551615" in
  let text _ = String.concat "" (List.init (i 6) (fun _ -> [| "a"; "\001"; "#"; "\""; "\\"; "\127"; "\xc3\xa9"; "\n"; "4"; "," |].(i 10))) in
  let rec value d : J.t = match if d = 0 then i 2 else i 5 with
    | 0 -> number () | 1 -> `String (text ()) | 2 | 3 -> `List (List.init (i 14) (fun _ -> value (d - 1))) | _ -> `Assoc (List.init (i 7) (fun _ -> (text (), value (d - 1)))) in
  let edges = `List (List.map (fun f -> `Float f) [ 0.; -0.; 5e-324; Float.max_float; Float.min_float; 1e15; 1e16; 1e17; 123456789012345678.; 1e-4; 1e-5; 0.00098; 0.1 +. 0.2; 9007199254740994. ]) in
  let r = line (envelope (`Assoc [ ("edges", edges); ("numbers", `List (List.init 1500 number)); ("values", `List (List.init 400 (fun _ -> value 4))) ])) in
  ignore (same "numbers and texts" [ r ] "observe SOCK");
  ignore (same "numbers and texts on one line" [ r ] "observe SOCK --json")

let () =
  let case name f = Alcotest.test_case name `Quick f in
  Alcotest.run "observe-march" [
    ("commands", [ case "the requests each command sends" test_requests; case "what goes wrong" test_errors; case "signed requests" test_signed; case "hosts reached over ssh" test_hosts;
                   case "the diagnose fixtures" test_fixtures; case "random nodes" test_random; case "numbers and layout" test_numbers ]) ]
