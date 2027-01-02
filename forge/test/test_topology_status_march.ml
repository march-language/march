(* `forge topology status`, and `forge status` in a topology app: the March
   program (forge/march/topology_status.march) against forge's OCaml code.

   A child of this process plays the nodes: each has a reload socket, which
   answers a request with the text the case has for it, and an observe socket.
   Processes are `sleep` commands, alive or ended.  A stand-in `ssh` keeps the
   script it gets, answers what the case says, and makes a tunnel as a symbolic
   link. *)

let ( // ) = Filename.concat
let q = Filename.quote
let read p = try In_channel.with_open_bin p In_channel.input_all with Sys_error _ -> ""
let write p s = Out_channel.with_open_bin p (fun oc -> output_string oc s)
let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false
let sub pat by s = Str.global_replace (Str.regexp pat) by s
let sh what cmd = if Sys.command cmd <> 0 then Alcotest.failf "%s: %s" what cmd
let wants what subs text = List.iter (fun s -> if not (has s text) then Alcotest.failf "%s: no %S in\n%s" what s text) subs

let resolve var = match Sys.getenv_opt var with
  | Some b when Sys.file_exists b -> if Filename.is_relative b then Sys.getcwd () // b else b
  | _ -> Alcotest.failf "%s names no file" var

(* One connection to node [n]: answers are in answers/n.VERB; an empty file:
   no answer for a long time; no file: hang up. *)
let talk d n c =
  let ic = Unix.in_channel_of_descr c in
  let rec next () =
    let verb = input_line ic in
    Out_channel.with_open_gen [ Open_append; Open_creat ] 0o644 (d // "requests") (fun oc -> output_string oc (n ^ " " ^ verb ^ "\n"));
    let file = d // "answers" // (n ^ "." ^ List.hd (String.split_on_char ' ' verb)) in
    if Sys.file_exists file then begin
      (match read file with "" -> Unix.sleep 30 | text -> ignore (Unix.write_substring c text 0 (String.length text)));
      if not (Filename.check_suffix n ".observe") then next ()
    end in
  (try next () with _ -> ()); close_in_noerr ic

let served = [ "a"; "b"; "c"; "a.observe" ]

let children = ref []
let dir = lazy (
  let d = Printf.sprintf "/tmp/forge_topo_%d" (Unix.getpid ()) in
  List.iter (fun x -> Unix.mkdir (d ^ x) 0o755) [ ""; "/bin"; "/p"; "/p/src"; "/home"; "/home/.march"; "/mh"; "/answers"; "/ssh" ];
  sh "setup" (Printf.sprintf "ln -s %s %s/bin/march" (q (resolve "MARCH_TEST_BIN")) d);
  (* A tunnel leads to the node whose name ends the name of the remote socket's host. *)
  write (d // "bin/ssh") (Printf.sprintf "#!/bin/sh\nd=%s\nfor a in \"$@\"; do before=\"$last\"; last=\"$a\"; case \"$a\" in /tmp/march_*:*) from=\"${a%%%%:*}\"; to=\"${a#*:}\";; esac; done\n\
    echo \"$@\" | sed 's|/tmp/march_[a-z]*_[0-9_]*.sock|LOCAL|' >> $d/calls\n\
    if [ -n \"$from\" ]; then h=\"${last#*@}\"; echo \"$from\" >> $d/tunnels; ln -s \"$d/${h%%%%.*}${to##*.sock}\" \"$from\"; exec sleep 60; fi\n\
    h=\"${before#*@}\"; cat >> $d/calls\n\
    if [ -f \"$d/ssh/$h\" ]; then cat \"$d/ssh/$h\"; fi\n\
    if [ -f \"$d/ssh/$h.status\" ]; then echo ' no such host ' >&2; exit \"$(cat \"$d/ssh/$h.status\")\"; fi\n" d);
  Unix.chmod (d // "bin/ssh") 0o755;
  let serve n =
    let s = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
    Unix.bind s (Unix.ADDR_UNIX (d // n)); Unix.listen s 8;
    (match Unix.fork () with
     | 0 -> ignore (Sys.signal Sys.sigpipe Sys.Signal_ignore);
       (* A child for each: one that does not answer must not stop the next. *)
       ignore (Sys.signal Sys.sigchld Sys.Signal_ignore);
       (try while true do let c, _ = Unix.accept s in (match Unix.fork () with 0 -> talk d n c; Unix._exit 0 | _ -> Unix.close c) done with _ -> ()); Unix._exit 0
     | pid -> Unix.close s; children := pid :: !children) in
  List.iter serve served;
  let me = Unix.getpid () in
  at_exit (fun () -> if Unix.getpid () = me then begin
      List.iter (fun p -> try Unix.kill p Sys.sigkill; ignore (Unix.waitpid [] p) with Unix.Unix_error _ -> ()) !children;
      ignore (Sys.command ("rm -rf " ^ q d)) end);
  d)

(* A process that runs, and one that has ended. *)
let running = lazy (let p = Unix.create_process "sleep" [| "sleep"; "600" |] Unix.stdin Unix.stdout Unix.stderr in children := p :: !children; p)
let ended = lazy (let p = Unix.create_process "true" [| "true" |] Unix.stdin Unix.stdout Unix.stderr in ignore (Unix.waitpid [] p); p)

type outcome = { status : int; out : string; err : string; asked : string; calls : string }

let run ~bin args =
  let d = Lazy.force dir in
  List.iter (fun f -> try Sys.remove (d // f) with Sys_error _ -> ()) [ "requests"; "calls" ];
  let status = Sys.command (Printf.sprintf
    "cd %s/p && env HOME=%s/home MARCH_HOME=%s/mh MARCH_STDLIB=%s MARCH_RUNTIME_DIR=%s FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s PATH=%s/bin:\"$PATH\" %s %s > %s/out 2> %s/err"
    d d d (q (resolve "MARCH_TEST_STDLIB_DIR")) (q (resolve "MARCH_TEST_RUNTIME_DIR")) (q bin) d (q (resolve "MARCH_TEST_FORGE_BIN")) args d d) in
  let err = read (d // "err") in
  if bin <> "off" && not (has "forge: running" err) then Alcotest.failf "%s: the March program did not run" args;
  { status; out = read (d // "out"); err = sub "^forge: running .*\n" "" err; asked = read (d // "requests"); calls = read (d // "calls") }

let app = "mod App do\n  protocol Echo do\n    ask: Client -> Server : Int\n    answer: Server -> Client : Int\n  end\n  fn serve(x) do x end\nend\n"
let topology = "[roles]\n\"Echo.Server\" = { body = \"App.serve\" }\n\n[pool.a]\nserves = [\"Echo.Server\"]\n\n[pool.b]\ninitiates = [\"Echo.Client\"]\nisolate = true\n"
let prod = "[pool.a]\nhosts = [\"root@a\", \"c\"]\n\n[pool.b]\nhosts = [\"deploy@b.example\"]\n\n[backend]\nkind = \"ssh\"\n"
let usual = [ ("p/forge.toml", "[package]\nname = \"app\"\nversion = \"0.1.0\"\n"); ("p/src/app.march", app); ("p/topology.toml", topology); ("p/topology.prod.toml", prod);
              ("home/.march/ed25519_secret.key", March_ed25519.Ed25519.pk_to_base64 (Bytes.make 64 'k') ^ "\n") ]

(* [words]: compare what is said in an error only up to its first colon; the
   JSON readers have words of their own. *)
let same ?(args = "topology status") ?(words = true) what files =
  let d = Lazy.force dir in
  sh "clean" (Printf.sprintf "cd %s && rm -rf p home/.march answers ssh && mkdir p home/.march answers ssh" d);
  List.iter (fun (name, text) -> sh "mkdir" ("mkdir -p " ^ q (Filename.dirname (d // name))); write (d // name) text) (usual @ files);
  let a = run ~bin:"off" args in
  let b = run ~bin:(resolve "MARCH_TEST_FORGE_MARCH_BIN") args in
  let text part = Alcotest.(check string) (what ^ ": " ^ part) in
  let cut s = if words then s else String.sub s 0 (min 20 (String.length s)) in
  text "stdout" a.out b.out; text "stderr" (cut a.err) (cut b.err); text "the requests" a.asked b.asked; text "the calls" a.calls b.calls;
  Alcotest.(check int) (what ^ ": the status") a.status b.status;
  a

let prefix n = List.map (fun (v, t) -> (Printf.sprintf "answers/%s.%s" n v, t))
let old_server n = prefix n [ ("VERSIONS_DETAIL", "SLOT 0 App.f aa 0 (none) 0\nEND\n"); ("PINS", "ERR unknown_command\n"); ("COMPACT", "ERR unknown_command\n"); ("HCR_INFO", "ERR unknown_command\n"); ("SLOTS", "ERR unknown_command\n") ]
let server ?(restored = "RESTORED entries:1 skipped:0 mode:replayed stack:1 manifest:m topology:-") ?(info = "HCR_INFO target:linux/amd64 abi:1 prefix:App key:ab") n slots =
  prefix n [ ("VERSIONS_DETAIL", restored ^ "\n" ^ slots ^ "END\n"); ("PINS", "EPOCH 3 pins:0 current\nCOUNTERS a:1\nEND\n"); ("COMPACT", "STACK entries:1 functions:1 deploys:1 artifacts:1 cas_bytes:2048\n");
             ("HCR_INFO", info ^ "\n"); ("SLOTS", "SLOTS base:4 added:1 max:9 slot_bytes:8 images:2\n") ]
let slot i name code at = Printf.sprintf "SLOT %d %s %s %d key 1\n" i name code at

let node ?(pool = "a") ?socket ?status name pid =
  let d = Lazy.force dir in
  `Assoc ([ ("name", `String name); ("pool", `String pool); ("pid", `Int pid); ("port", `Int 7946);
            ("socket", match socket with Some s -> `String (d // s) | None -> `Null); ("labels", `List [ `String "eu" ]);
            ("status", `String (d // "p/.forge/run" // Option.value ~default:"none" status)); ("log", `String "l") ])
let state ?(version = 1) ?(owner = 0) nodes =
  ("p/.forge/run/state.json", Yojson.Safe.to_string (`Assoc [ ("version", `Int version); ("forge_pid", `Int owner); ("env", `Null); ("started_at", `Float 1.5); ("nodes", `List nodes) ]))
let reports name text = ("p/.forge/run" // name, text)

let test_local () =
  let up = Lazy.force running and down = Lazy.force ended in
  let a = same "several processes"
      ([ state [ node "a-1" up ~socket:"a" ~status:"1"; node "a-2" up ~status:"2"; node "b-1" down ~pool:"b" ~socket:"b" ~status:"1"; node "b-2" up ~socket:"b" ~status:"3"; node "b-3" up ~socket:"nowhere"; node "one" 1; node "zero" 0 ];
         reports "1" "topology 0123456789abcdef\noffers Echo.Server, ,Other.Role ,\ndraining 2\nrunning 1\ntopology second\n"; reports "2" "offers\n\ntopology  compiled \nrunning x\n"; reports "3" "offers A.B\n" ]
       @ server "a" (slot 0 "App.f" "aa" 0 ^ slot 1 "App.g" "bb" 5) @ old_server "b") in
  Alcotest.(check int) "it went well" 0 a.status;
  wants "the report" [ "a-1 (pool a, pid "; "  topology: 0123456789ab\n  offers: Echo.Server, Other.Role\n  sessions running: 1; offers draining: 2\n"; "  reload server: 2 unit(s), 1 hot-patched (target linux/amd64)\n  restored at start: 1 patch entry (0 skipped), mode replayed\n  patch stack: 1 persisted";
                       "  Slots: 4 base"; "  EPOCH 3"; "  topology: as built\n  offers: (none)\n"; "port 7946): NOT RUNNING"; "has not reported its offers yet"; "unreachable (No such file or directory)" ] a.out;
  List.iteri (fun i (restored, info) -> ignore (same (Printf.sprintf "what a server says, %d" i) (state [ node "n" up ~socket:"a" ] :: server ~restored ~info "a" "")))
    [ ("RESTORED entries:0 skipped:0 mode:none stack:0 manifest:m topology:-", "HCR_INFO target: abi: prefix: key:"); ("RESTORED entries:2 skipped:1 mode:none stack:0 manifest:m topology:t more", "HCR_INFO target:t abi:1 prefix:p");
      ("RESTORED entries:0 skipped:0 mode:off stack:0 manifest: topology:", "HCR_INFO target:t abi:1 prefix:p key:k more"); ("RESTORED entries:x skipped:0 mode:off stack:0 manifest:m topology:t", "HCR_INFO abi:1 target:t prefix:p key:k");
      ("RESTORED entries:1 skipped:0 mode:off", "HCR_INFOS target:t abi:1 prefix:p key:k"); ("RESTORE entries:1 skipped:0 mode:off stack:0 manifest:m topology:t", "HCR_INFO target:t prefix:p abi:1 key:k") ];
  let b = same "a server that does not answer" [ state [ node "n" up ~socket:"a"; node "m" up ~socket:"b" ]; ("answers/a.VERSIONS_DETAIL", ""); ("answers/b.VERSIONS_DETAIL", "END\n") ] in
  wants "no answer" [ "unreachable (Resource temporarily unavailable)"; "unreachable (connection closed)" ] b.out;
  (* The overlay names no environment with hosts, and a topology with an error still has its processes. *)
  let n = [ state ~owner:up [ node "n" down ] ] in
  wants "forge runs" [ "NOT RUNNING" ] (same "only forge itself runs" n).out;
  ignore (same ~args:"topology status --env nope" "no such overlay" n);
  ignore (same "a topology that is wrong" (("p/topology.toml", topology ^ "\n[pool.c]\nserves = [\"No.Such\"]\n") :: n));
  ignore (same "a topology that is no TOML" (("p/topology.toml", "= 1\n") :: n));
  ignore (same ~args:"topology status --env prod" "an overlay that is wrong" (("p/topology.prod.toml", "[pool.zz]\nhosts = 1\n") :: n))

let test_no_processes () =
  let down = Lazy.force ended in
  let fails ?args ?words what files want =
    let o = same ?args ?words what files in
    Alcotest.(check int) (what ^ ": the status") 1 o.status; wants what [ want ] o.err in
  let none = "error: no local cluster is running for this project" in
  fails "no state" [] none;
  fails "all have ended" [ state ~owner:down [ node "n" down; node "m" (-1) ] ] none;
  fails "no nodes" [ state ~owner:down [] ] none;
  fails "another version" [ state ~version:2 [] ] "error: state.json: unknown version (expected 1)";
  let file text = [ ("p/.forge/run/state.json", text) ] in
  List.iter (fun t -> fails ~words:false t (file t) "error: ") [ "{"; "{\"version\":1}"; "{\"version\":1,\"forge_pid\":\"x\",\"nodes\":[]}"; "{\"version\":1,\"forge_pid\":1,\"nodes\":[{\"name\":\"n\"}]}" ]

let record host pool = Printf.sprintf "{\"host\":\"%s\",\"pool\":\"%s\",\"node\":\"n\",\"target\":\"linux/amd64\",\"triple\":\"t\",\"uname\":\"u\",\"initialized_at\":5}" host pool
let manifest fns = "# march-hcr-manifest v2\n# cas_hash 00\n" ^ String.concat "" (List.map (fun (n, c) -> Printf.sprintf "%s %s sig callers: caps=\n" n c) fns)

let test_ssh () =
  let args = "topology status --env prod" in
  let many = List.init 7 (fun i -> Printf.sprintf "App.f%d" i) in
  let slots code = String.concat "" (List.mapi (fun i n -> slot i n code i) many) in
  let files =
    [ ("ssh/a", "ACTIVE active\n---\ntopology abc\noffers Echo.Server\n"); ("ssh/c", "ACTIVE inactive\n---\n"); ("ssh/b.example", "ACTIVE inactive\ntopology compiled\n");
      ("p/.forge/hosts/prod.json", "{\"hosts\":[" ^ record "root@a" "a" ^ "]}") ]
    @ server "a" (slots "new") @ server "b" (slots "same" ^ slot 9 "App.not_listed" "x" 0) in
  let shared = ("p/.forge/deploy/prod/shared.hcr_manifest", manifest (List.map (fun n -> (n, "old")) many @ [ ("App.gone", "x") ])) in
  let own = ("p/.forge/deploy/prod/b.hcr_manifest", manifest (List.map (fun n -> (n, "same")) many)) in
  let a = same ~args "three hosts" (shared :: own :: files) in
  Alcotest.(check int) "it went well" 0 a.status;
  wants "the report" [ "a-a (pool a, host root@a, port "; "a-c (pool a, host c, port 7946): NOT RUNNING\n"; "b-b.example (pool b, host deploy@b.example"; "  topology: as built";
                       "a-a: DRIFT: 7 function(s) differ from what forge last deployed (App.f0, App.f1, App.f2, App.f3, App.f4, ...); run `forge deploy --env prod`\n"; "b-b.example: running code matches what forge last deployed\n" ] a.out;
  wants "the calls" [ "BatchMode=yes"; "root@a sh -s\necho \"ACTIVE $(systemctl is-active 'march-a.service' "; "cat '/var/lib/march/app/run/a.status'"; "LOCAL:/var/lib/march/app/run/b.sock deploy@b.example" ] a.calls;
  ignore (same ~args "never deployed" files);
  ignore (same ~args "a manifest that is none" (("p/.forge/deploy/prod/shared.hcr_manifest", "App.f0 old s\n") :: files));
  let five = ("p/.forge/deploy/prod/shared.hcr_manifest", manifest (List.map (fun n -> (n, if n < "App.f5" then "old" else "new")) many)) in
  let b = same ~args "five differ" (five :: files) in
  wants "five" [ "5 function(s) differ from what forge last deployed (App.f0, App.f1, App.f2, App.f3, App.f4); run" ] b.out;
  let c = same ~args "a host that ssh cannot reach" (("ssh/a.status", "255") :: ("ssh/c", "no answer") :: files) in
  wants "not reached" [ "a-a (pool a, host root@a, port 7946): NOT RUNNING" ] c.out;
  let e = same ~args "a service without an answer" (List.map (fun (f, t) -> if f = "ssh/c" then (f, "ACTIVE active\n---\n") else (f, t)) files) in
  wants "no answer" [ "a-c (pool a, host c, port 7946)\n  has not reported its offers yet\n  reload server: unreachable (connection closed)\n" ] e.out;
  let fails what files want = let o = same ~args what files in Alcotest.(check int) what 1 o.status; wants what [ want ] o.err in
  fails "a damaged key" (("home/.march/ed25519_secret.key", "AAAA\n") :: files) "secret key is too short";
  fails "no hosts" [ ("p/topology.prod.toml", "[backend]\nkind = \"ssh\"\n") ] "the topology lists no hosts";
  fails "a host in two pools" [ ("p/topology.prod.toml", "[pool.a]\nhosts = [\"h\"]\n[pool.b]\nhosts = [\"h\"]\n[backend]\nkind = \"ssh\"\n") ] "host h is listed in pools a and b";
  let left = List.filter (fun f -> f <> "" && (match Unix.lstat f with _ -> true | exception Unix.Unix_error _ -> false)) (String.split_on_char '\n' (read (Lazy.force dir // "tunnels"))) in
  Alcotest.(check (list string)) "no tunnel is left behind" [] left

let test_status () =
  let up = Lazy.force running in
  let files = [ state [ node "a-1" up ~socket:"a"; node "a-2" up; node "b-1" up ~socket:"b" ];
                ("answers/a.observe.SNAPSHOT", "{\"proto\":\"march.observe/1\",\"at_ms\":5,\"data\":{\"mem\":{\"actors\":3,\"queued_messages\":2,\"rss_bytes\":null}}}\n") ] @ old_server "a" @ old_server "b" in
  let a = same ~args:"status" "forge status" files in
  wants "both halves" [ "a-1 (pool a, pid "; "\na-1: "; "b-1: observe unavailable (connect: No such file or directory)\n" ] a.out;
  if has "\na-2: " a.out then Alcotest.fail "a node without a socket was asked";
  wants "JSON" [ "\"topology\":\"a-1 (pool a" ] (same ~args:"status --json" "as JSON" files).out;
  let b = same ~args:"status --env prod" "over ssh" (("ssh/a", "ACTIVE active\n---\n") :: old_server "a") in
  wants "over ssh" [ "a-a: " ] b.out;
  Alcotest.(check int) "nothing runs" 1 (same ~args:"status" "nothing runs" []).status

let () =
  let case name f = Alcotest.test_case name `Quick f in
  Alcotest.run "topology-status-march" [ ("status", [ case "processes here" test_local; case "no processes" test_no_processes; case "hosts over ssh" test_ssh; case "forge status" test_status ]) ]
