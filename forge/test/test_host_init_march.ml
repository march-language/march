(* `forge host init`: the March program (forge/march/host_init.march) against
   forge's OCaml code.

   The stand-in `ssh` keeps the script it was given and how it was called, and
   answers what the case says.  It never runs the script, which would change
   this machine; test_host_init.ml runs the OCaml code's script in a scratch
   directory and in a container, and here both versions have to send the same
   bytes.  Each version has a copy of the same project.  Compared: the scripts,
   the calls, the report, the exit status, and the files under .forge/. *)

module C = March_forge.Cmd_cluster

let ( // ) = Filename.concat
let q = Filename.quote
let read p = In_channel.with_open_bin p In_channel.input_all
let write p s = Out_channel.with_open_bin p (fun oc -> output_string oc s)
let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false
let sub pat by s = Str.global_replace (Str.regexp pat) by s
let sh what cmd = if Sys.command cmd <> 0 then Alcotest.failf "%s: %s" what cmd

let resolve var = match Sys.getenv_opt var with
  | Some b when Sys.file_exists b -> if Filename.is_relative b then Sys.getcwd () // b else b
  | _ -> Alcotest.failf "%s names no file" var

let tmp = lazy (
  let t = Filename.temp_dir "forge_host_init" "" in
  at_exit (fun () -> if Sys.file_exists t then ignore (Sys.command ("rm -rf " ^ q t)));
  sh "setup" (Printf.sprintf "cd %s && mkdir bin tmp && ln -s %s bin/march" (q t) (q (resolve "MARCH_TEST_BIN")));
  (* $SSH_DIR: answer.HOST, status.HOST; what was asked goes to `calls`. *)
  write (t // "bin/ssh") "#!/bin/sh\nfor a in \"$@\"; do before=\"$last\"; last=\"$a\"; done\nh=\"${before#*@}\"\n\
                          { echo \"CALL $*\"; cat; echo \"END\"; } >> \"$SSH_DIR/calls\"\n\
                          if [ -f \"$SSH_DIR/answer.$h\" ]; then cat \"$SSH_DIR/answer.$h\"; else echo 'UNAME Linux x86_64'; fi\n\
                          if [ -f \"$SSH_DIR/status.$h\" ]; then echo ' it broke ' >&2; exit \"$(cat \"$SSH_DIR/status.$h\")\"; fi\n";
  Unix.chmod (t // "bin/ssh") 0o755;
  t)

let key = lazy (March_ed25519.Ed25519.keygen ())
let app = "mod App do\n  protocol Echo do\n    ask: Client -> Server : Int\n    answer: Server -> Client : Int\n  end\n  fn serve(x) do x end\nend\n"
let topology = "[roles]\n\"Echo.Server\" = { body = \"App.serve\" }\n\n[pool.a]\nserves = [\"Echo.Server\"]\ncaps = [\"IO.Process\", \"IO.Console\", \"IO.Console\"]\npublic = [8080, 443]\n\n\
                [pool.b]\nserves = [\"Echo.Server\"]\ninitiates = [\"Echo.Client\"]\ncaps = []\n"
let prod = "[pool.a]\nhosts = [{ host = \"root@web-1\", labels = [\"edge\", \"eu\"] }, \"web-3\"]\n\n[pool.b]\nhosts = [\"deploy@web-2\"]\n\n[backend]\nkind = \"ssh\"\n"
let manifest = "[package]\nname = \"app\"\nversion = \"0.1.0\"\n"

type outcome = { status : int; out : string; err : string; calls : string; kept : (string * string) list }

(* The files under .forge/, with the times of this run left out. *)
let kept_in root =
  let rec all d = List.concat_map (fun n -> let p = d // n in if Sys.is_directory p then all p else [ p ]) (List.sort compare (Array.to_list (Sys.readdir d))) in
  let base = root // ".forge" in
  if not (Sys.file_exists base) then []
  else
    List.map (fun p ->
        let name = String.sub p (String.length base + 1) (String.length p - String.length base - 1) in
        (Printf.sprintf "%s %o" name (Unix.stat p).Unix.st_perm, sub "\"initialized_at\": 1[0-9][0-9.]+[0-9]" "\"initialized_at\": NOW" (read p))) (all base)

let run ?(cwd = ".") ~root ~bin args =
  let t = Lazy.force tmp in
  (try Sys.remove (root // "ssh/calls") with Sys_error _ -> ());
  let status = Sys.command (Printf.sprintf
    "cd %s && umask 022 && env HOME=%s MARCH_HOME=%s TMPDIR=%s SSH_DIR=%s FORGE_SSH_CONFIG=%s MARCH_STDLIB=%s MARCH_RUNTIME_DIR=%s FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s PATH=%s/bin:\"$PATH\" %s host init %s > %s/out 2> %s/err"
    (q (root // "p" // cwd)) (q (root // "home")) (q (root // "mh")) (q (t // "tmp")) (q (root // "ssh")) "'/a config'" (q (resolve "MARCH_TEST_STDLIB_DIR")) (q (resolve "MARCH_TEST_RUNTIME_DIR"))
    (q bin) (q t) (q (resolve "MARCH_TEST_FORGE_BIN")) args (q root) (q root)) in
  let clean s = Str.global_replace (Str.regexp_string root) "ROOT" s in
  let err = read (root // "err") in
  if bin <> "off" && not (has "forge: running" err) then Alcotest.failf "%s: the March program did not run" args;
  { status; out = clean (read (root // "out")); err = clean (sub "^forge: running .*\n" "" err);
    calls = (try read (root // "ssh/calls") with Sys_error _ -> ""); kept = kept_in (root // "p") }

let count = ref 0

(* A project with [files] on top of the usual ones. *)
let project files =
  incr count;
  let root = Lazy.force tmp // Printf.sprintf "%d" !count in
  let put (name, text) = sh "mkdir" ("mkdir -p " ^ q (Filename.dirname (root // name))); write (root // name) text in
  List.iter put ([ ("ssh/none", ""); ("mh/none", ""); ("home/.march/ed25519_secret.key", March_ed25519.Ed25519.pk_to_base64 (snd (Lazy.force key)) ^ "\n");
                   ("p/forge.toml", manifest); ("p/src/app.march", app); ("p/topology.toml", topology); ("p/topology.prod.toml", prod);
                   ("p/.forge/hosts/prod/cluster.secret", " 5ec2e7 \n") ] @ files);
  root

let copy root = incr count; let r = Lazy.force tmp // string_of_int !count in sh "copy" (Printf.sprintf "cp -Rp %s %s" (q root) (q r)); r

let march () = resolve "MARCH_TEST_FORGE_MARCH_BIN"

let compare_runs what a b =
  let text part = Alcotest.(check string) (what ^ ": " ^ part) in
  text "stdout" a.out b.out; text "stderr" a.err b.err;
  Alcotest.(check int) (what ^ ": the status") a.status b.status;
  text "what ssh was asked" a.calls b.calls;
  Alcotest.(check (list (pair string string))) (what ^ ": .forge/") a.kept b.kept

(* Both versions on copies of one project, twice each. *)
let same ?cwd ?(args = "--env prod") ?(again = true) what files =
  let root = project files in
  let other = copy root in
  let a = run ?cwd ~root ~bin:"off" args and b = run ?cwd ~root:other ~bin:(march ()) args in
  compare_runs what a b;
  if again then compare_runs (what ^ ", again") (run ?cwd ~root ~bin:"off" args) (run ?cwd ~root:other ~bin:(march ()) args);
  a

let wants what subs text = List.iter (fun s -> if not (has s text) then Alcotest.failf "%s: no %S in\n%s" what s text) subs

(* The files a script puts on the host, back from base64, whose padding reads
   as zeros here. *)
let files_in calls =
  let rec go path acc body = function
    | [] -> List.rev acc
    | l :: rest ->
      if has ".XXXXXX)" l then go (sub ".*mktemp '\\(.*\\)'\\.XXXXXX)" "\\1" l) acc [] rest
      else if l = "FORGE_EOF" then
        let b = Option.get (March_forge.Cmd_hot_reload.b64_decode_raw (String.concat "" (List.rev body))) in
        go path ((path, sub "\000+$" "" (Bytes.to_string b)) :: acc) [] rest
      else go path acc (l :: body) (if has "base64 -d" l then rest else rest) in
  let keep = List.filter (fun l -> not (has "base64 -d" l)) (String.split_on_char '\n' calls) in
  go "" [] [] keep

let test_scripts () =
  let answers = [ ("ssh/answer.web-1", "UNAME Linux aarch64\nok user march\nchanged /etc/march/app/a.env\n  changed  two words \nok x\nnote read this\nok\nchanged \nsomething else\n");
                  ("ssh/answer.web-2", "UNAME Plan9 mips\n") ] in
  let a = same "three hosts" answers in
  Alcotest.(check int) "it went well" 0 a.status;
  wants "the report" [ "3 host(s), shared-secret mode"; "a-web-1 (root@web-1, pool a): 2 changed (/etc/march/app/a.env,  two words), 2 unchanged; target linux/arm64\n  note: read this\n";
                       "a-web-3 (web-3, pool a): no change, 0 unchanged; target linux/amd64"; "target unknown: Plan9 mips" ] a.out;
  wants "the calls" [ "CALL -F /a config -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 root@web-1 sh -s\n" ] a.calls;
  let files = files_in a.calls in
  wants "the secret" [ "MARCH_CLUSTER_SECRET=5ec2e7\n" ] (List.assoc "/etc/march/app/a.env" files);
  wants "the policy" [ "IO.Console\nIO.Process\nserves Echo.Server\n" ] (List.assoc "/etc/march/app/a.policy" files);
  wants "the unit" [ "generated by `forge host init`"; "Environment=MARCH_NODE_LABELS=edge,eu"; "Environment=MARCH_CLUSTER_NODES=web-3:7946,web-2:7946" ] (List.assoc "/etc/systemd/system/march-a.service" files);
  wants "the secret is in no argument" [] "";
  List.iter (fun l -> if String.starts_with ~prefix:"CALL" l && has "5ec2e7" l then Alcotest.fail "the secret is in an argument") (String.split_on_char '\n' a.calls);
  let b = same ~args:"--env prod --no-firewall" "no firewall" [] in
  wants "no firewall" [ "note firewall not applied (--no-firewall" ] b.calls;
  (* Other ports, a drain, an isolated pool, a control plane, a key written in forge.toml. *)
  ignore (same "more of the topology"
            [ ("p/forge.toml", manifest ^ "[hot-reload]\npublic_key = \"THEKEY\"\nssh_host = \"h\"\n");
              ("p/topology.toml", topology ^ "isolate = true\n\n[drain]\nsoft_ms = 100\nhard_ms = 2001\n");
              ("p/topology.prod.toml", prod ^ "port = 7000\n\n[control]\ncandidates = \"edge\"\nport = 7100\n") ]);
  if Array.length (Sys.readdir (Lazy.force tmp // "tmp")) > 0 then
    Alcotest.failf "left in the temporary directory: %s" (String.concat " " (Array.to_list (Sys.readdir (Lazy.force tmp // "tmp"))))

let test_records () =
  let record host pool at = Printf.sprintf "{\"host\":\"%s\",\"pool\":\"%s\",\"node\":\"n\",\"target\":\"linux/amd64\",\"triple\":\"t\",\"uname\":\"u\",\"initialized_at\":%s}" host pool at in
  let old = Printf.sprintf "{\"version\":1,\"env\":\"prod\",\"hosts\":[%s]}" (String.concat "," [ record "root@web-1" "a" "5"; record "root@web-1" "z" "6.25"; record "gone" "a" "7" ]) in
  let a = same "records kept" [ ("p/.forge/hosts/prod.json", old); ("ssh/status.web-3", "7"); ("ssh/answer.web-3", "half\n") ] in
  Alcotest.(check int) "one host failed" 1 a.status;
  wants "the failure" [ "a-web-3 (web-3): FAILED: exit 7: it broke \n\nhalf\n"; "recorded in"; "1 host(s) failed: a-web-3" ] a.err;
  let kept = List.assoc "hosts/prod.json 644" a.kept in
  wants "the records" [ "\"initialized_at\": 6.25"; "\"initialized_at\": 7.0"; "\"host\": \"deploy@web-2\"" ] kept;
  if has "web-3" kept then Alcotest.fail "a host that failed was recorded";
  ignore (same "every host fails" [ ("ssh/status.web-1", "255"); ("ssh/status.web-2", "1"); ("ssh/status.web-3", "1") ])

(* Each version makes a secret of its own; the other then uses that one. *)
let test_new_secret () =
  List.iter (fun (first, second) ->
      let root = project [] in
      Sys.remove (root // "p/.forge/hosts/prod/cluster.secret");
      let a = run ~root ~bin:first "--env prod" in
      let file = root // "p/.forge/hosts/prod/cluster.secret" in
      if not (Str.string_match (Str.regexp "^[0-9a-f]+\n$") (read file) 0) || String.length (read file) <> 65 then Alcotest.failf "a secret of %S" (read file);
      Alcotest.(check int) "its mode" 0o600 (Unix.stat file).Unix.st_perm;
      compare_runs "the other version uses it" a (run ~root ~bin:second "--env prod")) [ ("off", march ()); (march (), "off") ]

(* What a certificate says: its body, without the serial, the key and the end. *)
let said_in cert =
  let raw = Bytes.to_string (Option.get (March_forge.Cmd_hot_reload.b64_decode_raw (String.trim cert))) in
  let n = Char.code raw.[2] in
  let start, len = if raw.[1] = '\xc4' then (3, n) else (4, (n * 256) + Char.code raw.[3]) in
  let hex = "[0-9a-f]" in
  String.sub raw start len |> sub ("[0-9]+-" ^ String.concat "" (List.init 32 (fun _ -> hex))) "SERIAL"
  |> sub (String.concat "" (List.init 64 (fun _ -> hex))) "KEY" |> sub "\xce\\(.\\|\n\\)\\(.\\|\n\\)\\(.\\|\n\\)\\(.\\|\n\\)" "END"

let test_certificates () =
  let operator = C.to_hex (Bytes.to_string (March_ed25519.Ed25519.seed_keypair (Bytes.make 32 'o'))) ^ "\n" in
  let files = [ ("p/.forge/cluster/operator.key", operator) ] in
  let nodes = [ "a-web-1"; "a-web-3"; "b-web-2" ] in
  let said root = List.map (fun n -> said_in (read (root // "p/.forge/hosts/prod/certs" // (n ^ ".cert")))) nodes in
  let keys root = List.map (fun n -> read (root // "p/.forge/hosts/prod/certs" // (n ^ ".key"))) nodes in
  let meta root n = root // "p/.forge/hosts/prod/certs" // (n ^ ".meta") in
  let made = List.map (fun (first, second) ->
      let root = project files in
      let args = "--env prod --trust-domain example.org" in
      let a = run ~root ~bin:first args in
      wants "certificate mode" [ "certificate mode" ] a.out;
      wants "the unit" [ "Environment=MARCH_NODE_CERT=/etc/march/app/certs/a-web-1.cert" ] (List.assoc "/etc/systemd/system/march-a.service" (files_in a.calls));
      List.iter (fun n -> Alcotest.(check int) "the key's mode" 0o600 (Unix.stat (root // "p/.forge/hosts/prod/certs" // (n ^ ".key"))).Unix.st_perm) nodes;
      compare_runs "the other version uses them" a (run ~root ~bin:second args);
      let before = said root and old_keys = keys root and old_cert = read (root // "p/.forge/hosts/prod/certs/a-web-1.cert") in
      (* Soon over, and for other roles: signed again, for the same keys. *)
      let until = int_of_float (Unix.time ()) in
      let roles = List.nth (String.split_on_char '\n' (read (meta root "a-web-1"))) 1 in
      write (meta root "a-web-1") (Printf.sprintf "%d\n%s\n" (until + (30 * 86400) - 5) roles);
      write (meta root "b-web-2") (Printf.sprintf "%d\nOther.Role:offer\n" (until + (80 * 86400)));
      write (meta root "a-web-3") (Printf.sprintf "%d\n%s\n" (until + (30 * 86400) + 600) roles);
      let other = read (root // "p/.forge/hosts/prod/certs/b-web-2.cert") in
      let third = read (root // "p/.forge/hosts/prod/certs/a-web-3.cert") in
      ignore (run ~root ~bin:first args);
      Alcotest.(check (list string)) "the same is said" before (said root);
      Alcotest.(check (list string)) "the keys stay" old_keys (keys root);
      if old_cert = read (root // "p/.forge/hosts/prod/certs/a-web-1.cert") then Alcotest.fail "a certificate that ends soon was kept";
      if other = read (root // "p/.forge/hosts/prod/certs/b-web-2.cert") then Alcotest.fail "a certificate for other roles was kept";
      Alcotest.(check string) "one with time left is kept" third (read (root // "p/.forge/hosts/prod/certs/a-web-3.cert"));
      before) [ ("off", march ()); (march (), "off") ] in
  Alcotest.(check (list string)) "both versions say the same" (List.hd made) (List.nth made 1);
  ignore (same ~args:"--env prod --operator-key gone" ~again:false "no operator key" [])

(* Capabilities that the compiler derives, and those of the topology runner. *)
let test_policies () =
  let unwritten = Str.global_replace (Str.regexp_string "caps = []\n") "" topology in
  (* examples/topology_app writes no `caps` for its pool `front`. *)
  let example = resolve "TOPOLOGY_APP_DIR" in
  let a = same ~again:false "derived capabilities"
      [ ("p/forge.toml", read (example // "forge.toml")); ("p/topology.toml", read (example // "topology.toml")); ("p/src/app.march", "mod App do end\n");
        ("p/src/topology_app.march", read (example // "src/topology_app.march"));
        ("p/topology.prod.toml", "[pool.front]\nhosts = [\"root@web-1\"]\n\n[backend]\nkind = \"ssh\"\n") ] in
  Alcotest.(check string) "nothing was said" "" a.err;
  wants "the policy" [ "IO.Console\n"; "IO.Spawn\nserves\n" ] (List.assoc "/etc/march/topology_app/front.policy" (files_in a.calls));
  let b = same ~again:false "a program that does not typecheck" [ ("p/topology.toml", unwritten) ] in
  wants "the warning" [ "warning: derived caps unavailable: " ] b.err;
  wants "the note" [ "pool b has no written caps and the compiler could not derive them" ] b.out;
  let deployed = "# march-hcr-manifest v2\n# cas_hash c\nROLE Echo.Server caps=IO.Clock,IO.Console via=IO.Clock:body>Topology.hook;IO.Console:body>Back.serve;IO.FileWrite:body>Back.serve>Topology.save;IO.Spawn:body>Topology.hook>x;IO.Mut:;broken\n\
                  ROLE Other.Role caps=IO.Process via=IO.Process:body>Topology.hook\nApp.serve h s\n" in
  let c = same ~again:false "what the runner needs" [ ("p/.forge/deploy/prod/shared.hcr_manifest", deployed) ] in
  Alcotest.(check string) "the policy" "IO.Clock\nIO.Spawn\nserves Echo.Server\n" (List.assoc "/etc/march/app/b.policy" (files_in c.calls))

let test_refused () =
  let case ?cwd ?args what files want =
    let a = same ?cwd ?args ~again:false what files in
    Alcotest.(check int) (what ^ ": the status") 1 a.status;
    Alcotest.(check string) (what ^ ": no host was asked") "" a.calls;
    wants what [ want ] a.err in
  case "not ssh" [ ("p/topology.prod.toml", "[pool.a]\nhosts = [\"h\"]\n") ] "(with topology.prod.toml) does not say `[backend] kind = \"ssh\"`";
  case ~args:"" "no overlay" [] "the topology does not say";
  case ~args:"--env nope" "an overlay that is not there" [] "the topology does not say";
  case "one host in two pools" [ ("p/topology.prod.toml", Str.global_replace (Str.regexp_string "deploy@web-2") "web-3" prod) ] "host web-3 is listed in pools a and b";
  case "no hosts" [ ("p/topology.prod.toml", "[backend]\nkind = \"ssh\"\n") ] "the topology lists no hosts";
  case "a topology that does not parse" [ ("p/topology.toml", "[roles\n") ] "topology.toml:1";
  case "a role without a body" [ ("p/topology.toml", Str.global_replace (Str.regexp_string "App.serve") "App.gone" topology) ] "topology check failed";
  case "no signing key" [ ("home/.march/ed25519_secret.key", "!!!!") ] "secret key file is corrupt";
  case ~cwd:"../ssh" "no project" [] "error: ";
  case "a manifest that is not one" [ ("p/forge.toml", "[package\n") ] "error: "

let () =
  let case name f = Alcotest.test_case name `Quick f in
  Alcotest.run "host-init-march" [
    ("commands", [ case "the scripts" test_scripts; case "the records" test_records; case "a new secret" test_new_secret; case "certificates" test_certificates;
                   case "policies" test_policies; case "what is refused" test_refused ]) ]
