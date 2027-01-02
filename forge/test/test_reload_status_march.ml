(* `forge hot-reload status`: the March program
   (forge/march/reload_status.march, reload_client.march) against forge's OCaml
   code.

   A child of this process plays three reload servers.  Each answers a request
   with the text the case has for it, in small pieces, and keeps the connection
   open.  A stand-in `ssh` makes the tunnel as a symbolic link. *)

let ( // ) = Filename.concat
let q = Filename.quote
let read p = try In_channel.with_open_bin p In_channel.input_all with Sys_error _ -> ""
let write p s = Out_channel.with_open_bin p (fun oc -> output_string oc s)
let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false

let resolve var = match Sys.getenv_opt var with
  | Some b when Sys.file_exists b -> if Filename.is_relative b then Sys.getcwd () // b else b
  | _ -> Alcotest.failf "%s names no file" var

let verbs = [ "VERSIONS_DETAIL"; "PINS"; "COMPACT"; "SLOTS" ]

(* One connection: the answers of server [n] are in n.VERB; none: hang up. *)
let talk d n c =
  let ic = Unix.in_channel_of_descr c in
  let rec next () =
    let verb = input_line ic in
    Out_channel.with_open_gen [ Open_append; Open_creat ] 0o644 (d // "requests") (fun oc -> output_string oc (n ^ " " ^ verb ^ "\n"));
    let file = d // (n ^ "." ^ verb) in
    if Sys.file_exists file then begin
      let text = read file in
      let rec send off = if off < String.length text then begin
          let k = Unix.write_substring c text off (min 700 (String.length text - off)) in
          if off < 3000 then Unix.sleepf 0.002;
          send (off + k) end in
      send 0; next ()
    end in
  (try next () with _ -> ()); close_in_noerr ic

let node = lazy (
  let d = Printf.sprintf "/tmp/forge_reload_%d" (Unix.getpid ()) in
  List.iter (fun x -> Unix.mkdir (d ^ x) 0o755) [ ""; "/bin"; "/p" ];
  write (d // "bin/ssh") (Printf.sprintf "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in /tmp/march_*:*) from=\"${a%%%%:*}\"; to=\"${a#*:}\";; esac; done\n\
                                          echo \"$@\" | sed 's|/tmp/march_[a-z]*_[0-9_]*.sock|LOCAL|' >> %s/ssh.log\necho \"$from\" >> %s/tunnels\nln -s \"$to\" \"$from\"\nexec sleep 60\n" d d);
  Unix.chmod (d // "bin/ssh") 0o755;
  let pids = List.map (fun n ->
      let s = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
      Unix.bind s (Unix.ADDR_UNIX (d // n)); Unix.listen s 8;
      match Unix.fork () with
      | 0 -> ignore (Sys.signal Sys.sigpipe Sys.Signal_ignore); (try while true do talk d n (fst (Unix.accept s)) done with _ -> ()); Unix._exit 0
      | pid -> Unix.close s; pid) [ "a"; "b"; "c" ] in
  let me = Unix.getpid () in
  at_exit (fun () -> if Unix.getpid () = me then begin
      List.iter (fun p -> try Unix.kill p Sys.sigkill; ignore (Unix.waitpid [] p) with Unix.Unix_error _ -> ()) pids;
      ignore (Sys.command ("rm -rf " ^ q d)) end);
  d)

type outcome = { status : int; out : string; err : string; asked : string; ssh : string }

let run d ~bin args =
  List.iter (fun f -> try Sys.remove (d // f) with Sys_error _ -> ()) [ "requests"; "ssh.log" ];
  let status = Sys.command (Printf.sprintf "cd %s/p && env HOME=%s FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s PATH=%s/bin:\"$PATH\" %s hot-reload status %s > %s/out 2> %s/err" d d (q bin) d
                              (q (resolve "MARCH_TEST_FORGE_BIN")) args d d) in
  let err = read (d // "err") in
  if bin <> "off" && not (has "forge: running" err) then Alcotest.failf "%s: the March program did not run" args;
  { status; out = read (d // "out"); err = Str.global_replace (Str.regexp "^forge: running .*\n") "" err; asked = read (d // "requests"); ssh = read (d // "ssh.log") }

(* [nodes]: what each server answers, as (server, [verb, text]). *)
let same what ~toml ?(args = "") nodes =
  let d = Lazy.force node in
  List.iter (fun n -> List.iter (fun v -> try Sys.remove (d // (n ^ "." ^ v)) with Sys_error _ -> ()) verbs) [ "a"; "b"; "c" ];
  List.iter (fun (n, answers) -> List.iter (fun (v, text) -> write (d // (n ^ "." ^ v)) text) answers) nodes;
  write (d // "p/forge.toml") ("[package]\nname = \"p\"\nversion = \"0.1.0\"\n" ^ Str.global_replace (Str.regexp_string "DIR") d toml);
  let a = run d ~bin:"off" args in
  let b = run d ~bin:(resolve "MARCH_TEST_FORGE_MARCH_BIN") args in
  let text part = Alcotest.(check string) (what ^ ": " ^ part) in
  text "stdout" a.out b.out; text "stderr" a.err b.err; text "the requests" a.asked b.asked; text "ssh" a.ssh b.ssh;
  Alcotest.(check int) (what ^ ": the status") a.status b.status;
  a

let wants what subs text = List.iter (fun s -> if not (has s text) then Alcotest.failf "%s: no %S in\n%s" what s text) subs

let one = "[hot-reload]\nssh_host = \"root@a\"\nsocket = \"DIR/a\"\n"
let env name host = Printf.sprintf "[[hot-reload.env]]\nname = \"%s\"\nssh_host = \"u@%s\"\nsocket = \"DIR/%s\"\n" name host host
let three = "[hot-reload]\n" ^ env "eu" "a" ^ env "us" "b" ^ env "eu" "c"

(* In the middle of its second, minute, hour or day, so that the two runs see
   the same age. *)
let ago s = Printf.sprintf "%.0f" ((Unix.gettimeofday () -. s) *. 1000.)
let signer = String.make 64 'f'
let old_server = [ ("PINS", "ERR unknown_command\n"); ("COMPACT", "ERR unknown_command\n"); ("SLOTS", "ERR unknown_command\n") ]

let test_one () =
  let slots = String.concat "\n"
      [ "RESTORED entries:1 skipped:0 mode:replayed stack:1 manifest:m topology:-"; "SLOT 0 App.f 0123456789abcdef 0 (none) 0"; "SLOT 1 App.g 01234567 " ^ ago 90. ^ " " ^ signer ^ " 3";
        "SLOT 2 App.a_function_with_a_name_that_is_longer_than_the_column short " ^ ago 5400. ^ " key"; "SLOT 3 App.h h " ^ ago 129600. ^ " " ^ signer ^ " x"; "SLOT 4 App.later h " ^ ago (-3600.) ^ " abcdefgh 1 more";
        "SLOT x App.no h 0 k 1"; "SLOT 5 App.no h soon k 1"; "SLOT 6 App.no h 0"; "SLOTS"; ""; "SLOT 7 App.caf\xc3\xa9 h 0 (none)"; "END\n" ] in
  let full = [ ("VERSIONS_DETAIL", slots); ("PINS", "EPOCH 3 pins:0 current\n\nCOUNTERS a:1 b:2\nEND\n"); ("COMPACT", "\n\nSTACK entries:2 functions:1 deploys:1 artifacts:3 cas_bytes:1280\n"); ("SLOTS", "SLOTS base:412 added:37 max:64 slot_bytes:9 images:1\n") ] in
  let a = same "one server" ~toml:one [ ("a", full) ] in
  Alcotest.(check string) "the requests" "a VERSIONS_DETAIL\na PINS\na COMPACT\na SLOTS\n" a.asked;
  wants "one server" [ "Connecting to root@a...\nFunction "; "never (baseline)"; "(baseline)"; "1m ago"; "1h ago"; "1d ago"; "just now"; "01234567..."; "ffffffff..."; "\nEpochs:\n  EPOCH 3 pins:0 current\n  COUNTERS a:1 b:2\n";
                       "Patch stack: 2 persisted patches over 1 deploy (1 function), 3 artifacts, 1.2 KiB in the CAS\n  Slots: 412 base, 37 added; 1 patch image mapped\n" ] a.out;
  if has "App.no" a.out then Alcotest.fail "a line that is no slot was shown";
  let b = same "an old server" ~toml:one [ ("a", ("VERSIONS_DETAIL", "END\n") :: old_server) ] in
  wants "an old server" [ "(no registered functions)\n" ] b.out;
  (* Sizes around every half, and the words for one and many. *)
  List.iter (fun n ->
      let stack = Printf.sprintf "STACK entries:%d functions:%d deploys:%d artifacts:%d cas_bytes:%d\n" (n mod 3) (n mod 2) (1 + (n mod 2)) (1 + (n mod 3)) n in
      ignore (same (Printf.sprintf "%d bytes" n) ~toml:one [ ("a", [ ("VERSIONS_DETAIL", "END\n"); ("PINS", "END\n"); ("COMPACT", stack); ("SLOTS", Printf.sprintf "SLOTS base:1 added:0 max:0 slot_bytes:0 images:%d\n" (n mod 2)) ]) ]))
    [ 1; 1023; 1025; 1792; 2816; 3000; 1048575; 1048577; 1310720; 1835008; 99999999999 ];
  List.iter (fun (what, compact, slots) -> ignore (same what ~toml:one [ ("a", [ ("VERSIONS_DETAIL", "END\n"); ("PINS", "END\n"); ("COMPACT", compact); ("SLOTS", slots) ]) ]))
    [ ("a field is missing", "STACK entries:1 functions:1 deploys:1 artifacts:1\n", "SLOTS base:1\n"); ("a field too many", "STACK entries:1 functions:1 deploys:1 artifacts:1 cas_bytes:1 x:2\n", "SLOTS base:1 added:1 max:1 slot_bytes:1 images:2\n");
      ("other names", "STACK functions:1 entries:1 deploys:1 artifacts:1 cas_bytes:1\n", "SLOTS base:1 added:1 max:1 slot_bytes:1 images:b\n") ]

let test_many () =
  let answers slots = [ ("VERSIONS_DETAIL", slots ^ "END\n"); ("PINS", "EPOCH 1 pins:2\nEND\n"); ("COMPACT", "STACK entries:0 functions:0 deploys:0 artifacts:0 cas_bytes:0\n"); ("SLOTS", "ERR unknown_command\n") ] in
  let slot i name code = Printf.sprintf "SLOT %d %s %s 0 (none) 0\n" i name code in
  let a = answers (slot 0 "App.f" "aaaaaaaaaa" ^ slot 1 "App.g" "gg") in
  let b = answers (slot 0 "App.f" "bbbbbbbbbb" ^ slot 1 "App.g" "gg" ^ slot 2 "App.only" "x") in
  let c = [ List.hd (answers (slot 0 "App.f" "aaaaaaaaaa" ^ slot 1 "App.g" "gz")); ("PINS", "EPOCH 9 pins:0\nEND\n"); ("COMPACT", "ERR unknown_command\n"); ("SLOTS", "SLOTS base:1 added:2 max:3 slot_bytes:4 images:5\n") ] in
  let o = same "three servers" ~toml:three [ ("a", a); ("b", b); ("c", c) ] in
  wants "three servers" [ "Node          Function"; "us            App.only"; "  \xe2\x86\x90 drift\n"; "2 function(s) show cross-node drift"; "Epochs (us):"; "Patch stack (eu): no hot patches" ] o.out;
  let o = same "one group" ~toml:three ~args:"--env eu" [ ("a", a); ("b", b); ("c", c) ] in
  if has "Connecting to u@b" o.out then Alcotest.fail "a server of another group was asked";
  ignore (same "a group of one" ~toml:three ~args:"--env us" [ ("a", a); ("b", b); ("c", c) ]);
  ignore (same "no difference" ~toml:three [ ("a", a); ("b", a); ("c", a) ]);
  (* Many functions, whose lines are cut anywhere. *)
  let big = answers (String.concat "" (List.init 3000 (fun i -> slot i (Printf.sprintf "App.function_%d" i) (Digest.to_hex (Digest.string (string_of_int i)))))) in
  let o = same "many functions" ~toml:one [ ("a", big) ] in
  wants "the last of many" [ "App.function_2999 " ] o.out

let test_errors () =
  let all = [ ("VERSIONS_DETAIL", "SLOT 0 App.f a 0 (none) 0\nEND\n"); ("PINS", "END\n"); ("COMPACT", "ERR x\n"); ("SLOTS", "ERR x\n") ] in
  let fails what ~toml ?args nodes want =
    let o = same what ~toml ?args nodes in
    Alcotest.(check int) (what ^ ": the status") 1 o.status; wants what [ want ] o.err in
  List.iter (fun v -> fails ("it hangs up at " ^ v) ~toml:one [ ("a", List.remove_assoc v all) ] "error: connection closed") verbs;
  (* The server waits for a request after half a list, and the OCaml code waits for the rest: not tried. *)
  fails "two of three" ~toml:three [ ("b", all) ] "error: connection closed; connection closed";
  fails "no socket there" ~toml:"[hot-reload]\nssh_host = \"h\"\nsocket = \"/tmp/no_such_dir/s\"\n" [] "error: connect: No such file or directory";
  fails "no section" ~toml:"" [] "no [hot-reload] section in forge.toml";
  fails "no host" ~toml:"[hot-reload]\nsocket = \"s\"\n" [] "ssh_host is required";
  fails "no such group" ~toml:three ~args:"--env nope" [] "ssh_host is required";
  let d = Lazy.force node in
  let left = List.filter (fun f -> f <> "" && (match Unix.lstat f with _ -> true | exception Unix.Unix_error _ -> false)) (String.split_on_char '\n' (read (d // "tunnels"))) in
  Alcotest.(check (list string)) "no tunnel is left behind" [] left

let () =
  let case name f = Alcotest.test_case name `Quick f in
  Alcotest.run "reload-status-march" [ ("status", [ case "one server" test_one; case "several servers" test_many; case "what goes wrong" test_errors ]) ]
