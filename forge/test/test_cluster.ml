(** Tests for forge/lib/cmd_cluster.ml: the operator/node certificate tooling
    (distributed-deploys build step 11a). The certificate bytes forge writes
    must be byte-identical to stdlib/node_cert.march's canonical encoding, so
    the vector below is pinned in BOTH suites (test/stdlib/test_node_cert.march
    asserts the same hex); a drift in either encoder reddens one of them. *)

open March_forge

let seed b = String.make 32 (Char.chr b)
let op_sk = Bytes.to_string (March_ed25519.Ed25519.seed_keypair (Bytes.of_string (seed 1)))
let node_sk = Bytes.to_string (March_ed25519.Ed25519.seed_keypair (Bytes.of_string (seed 2)))

let test_pinned_vector () =
  Alcotest.(check string) "operator pubkey" "8a88e3dd7409f195fd52db2d3cba5d72ca6709bf1d94121bf3748801b40f6f5c" (Cmd_cluster.to_hex (Cmd_cluster.pubkey_of op_sk));
  Alcotest.(check string) "node pubkey" "8139770ea87d175f56a35466c34c7ecccb8d8a91b4ee37a25df60f5b8fc9b394" (Cmd_cluster.to_hex (Cmd_cluster.pubkey_of node_sk));
  let body = Cmd_cluster.cert_body ~node:"spiffe://example.org/pool/web/node/node-a"
      ~roles:["Checkout.Ledger:offer"] ~flags:["raw_send"] ~not_after:2000000000
      ~issuer:(Cmd_cluster.issuer_uri ~trust_domain:"example.org" (Cmd_cluster.pubkey_of op_sk))
      ~pubkey_hex:(Cmd_cluster.to_hex (Cmd_cluster.pubkey_of node_sk))
      ~serial:"00112233445566778899aabbccddeeff" in
  Alcotest.(check string) "canonical body" "98b26d617263682d6e6f64652d636572742d7631d9297370696666653a2f2f6578616d706c652e6f72672f706f6f6c2f7765622f6e6f64652f6e6f64652d6191b5436865636b6f75742e4c65646765723a6f6666657291a87261775f73656e64ce77359400d92e7370696666653a2f2f6578616d706c652e6f72672f6f70657261746f722f38613838653364643734303966313935d94038313339373730656138376431373566353661333534363663333463376563636362386438613931623465653337613235646636306635623866633962333934d9203030313132323333343435353636373738383939616162626363646465656666" (Cmd_cluster.to_hex body);
  Alcotest.(check string) "signature" "e8604e7d6a3c3cfbce93a90d76491d8ff87d49df9c7dd7e5cc0526f41733cb0a79450f0f9ff3caf7e9ddb4c2fa27bd71a3a7bfff8a24ac7a69827b9db3aec507" (Cmd_cluster.to_hex (Cmd_cluster.sign op_sk body))

let test_msgpack_forms () =
  let h v = Cmd_cluster.to_hex (Cmd_cluster.mp v) in
  Alcotest.(check string) "fixint" "7f" (h (Cmd_cluster.Int 127));
  Alcotest.(check string) "uint8" "cc80" (h (Cmd_cluster.Int 128));
  Alcotest.(check string) "uint32" "ce77359400" (h (Cmd_cluster.Int 2000000000));
  Alcotest.(check string) "neg fixint" "ff" (h (Cmd_cluster.Int (-1)));
  Alcotest.(check string) "fixstr" "a3616263" (h (Cmd_cluster.Str "abc"));
  Alcotest.(check string) "str8" ("d920" ^ Cmd_cluster.to_hex (String.make 32 'f'))
    (h (Cmd_cluster.Str (String.make 32 'f')));
  Alcotest.(check string) "bin8" "c4020102" (h (Cmd_cluster.Bin "\x01\x02"));
  Alcotest.(check string) "fixarray" "920102" (h (Cmd_cluster.Arr [Cmd_cluster.Int 1; Cmd_cluster.Int 2]))

(* Short root on purpose: record_hot binds a unix socket under this directory, and a socket
   path is capped near 104 bytes. macOS's $TMPDIR (/var/folders/...), under dune's action dir,
   already passes that (ENAMETOOLONG on the macOS CI leg), so prefer /tmp when it exists. *)
let with_tmpdir f =
  let root = if Sys.file_exists "/tmp" && Sys.is_directory "/tmp" then "/tmp"
    else Filename.get_temp_dir_name () in
  let d = Filename.concat root
      (Printf.sprintf "fc-%d-%d" (Unix.getpid ()) (Random.bits ())) in
  Unix.mkdir d 0o700;
  Fun.protect ~finally:(fun () -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote d)))) (fun () -> f d)

let test_keygen_cert_revoke () =
  with_tmpdir (fun d ->
    (match Cmd_cluster.run_keygen ~out_dir:d ~force:false () with
     | Ok _ -> () | Error e -> Alcotest.fail e);
    (match Cmd_cluster.run_keygen ~out_dir:d ~force:false () with
     | Ok _ -> Alcotest.fail "keygen overwrote an existing operator.key"
     | Error _ -> ());
    let key_perm = (Unix.stat (Filename.concat d "operator.key")).Unix.st_perm in
    Alcotest.(check int) "operator.key is 0600" 0o600 key_perm;
    let ok = Filename.concat d "operator.key" in
    (match Cmd_cluster.run_cert ~name:"node-a" ~roles:"Checkout.Ledger:offer" ~flags:"raw_send"
             ~days:30 ~seconds:None ~trust_domain:"example.org" ~pool:"web" ~operator_key:ok
             ~node_key:None ~out_dir:d () with
     | Ok _ -> () | Error e -> Alcotest.fail e);
    Alcotest.(check bool) "node-a.cert written" true (Sys.file_exists (Filename.concat d "node-a.cert"));
    Alcotest.(check bool) "node-a.key written" true (Sys.file_exists (Filename.concat d "node-a.key"));
    (match Cmd_cluster.run_cert ~name:"node-b" ~roles:"Checkout.Ledger" ~flags:"" ~days:1
             ~seconds:None ~trust_domain:"t" ~pool:"p" ~operator_key:ok ~node_key:None ~out_dir:d () with
     | Ok _ -> Alcotest.fail "a role without :offer/:initiate was accepted"
     | Error _ -> ());
    (match Cmd_cluster.run_revoke ~serial:"" ~node:"" ~trust_domain:"t" ~pool:"p" ~operator_key:ok () with
     | Ok _ -> Alcotest.fail "revoke with neither --serial nor --node succeeded"
     | Error _ -> ());
    match Cmd_cluster.run_revoke ~serial:"abc" ~node:"" ~trust_domain:"t" ~pool:"p" ~operator_key:ok () with
    | Ok tok -> Alcotest.(check bool) "token is base64 text" true (String.length tok > 0)
    | Error e -> Alcotest.fail e)

(* ── step 12b: certificate items in a release ──────────────────────────── *)

(* The same release text is pinned in test/stdlib/test_control.march
   ("the item lines are forge's, byte for byte"): forge signs exactly what
   Control.signed_text reads back. *)
let pinned_items_text =
  "release v1\nseq 7\nparent none\nenv prod\ntopology -\nstep 1 pools:* hosts:all do:certs gate:none\n\
   cert node-a Q0VSVA==\nrevoke UkVWMQ==\nrevoke UkVWMg==\n"

let items_release () =
  let open Control_release in
  ({ seq = 7; parent = no_parent; env = "prod"; topology = "-"; builds = [];
     steps = [ { id = 1; pools = [ "*" ]; hosts = All; action = Certs; gate = No_gate; batch = 0 } ];
     lines = []; drain = None; signature = "" },
   { certs = [ ("node-a", "Q0VSVA==") ]; revokes = [ "UkVWMQ=="; "UkVWMg==" ] })

let test_release_items () =
  let r, items = items_release () in
  Alcotest.(check string) "signed text" pinned_items_text (Control_release.signed_text_with items r);
  Alcotest.(check string) "no items: the 12a text" (Control_release.signed_text r)
    (Control_release.signed_text_with Control_release.no_items r);
  let sk = Bytes.of_string node_sk in
  let signed = Control_release.sign_with ~sk items r in
  Alcotest.(check bool) "the signature covers the items" true
    (March_ed25519.Ed25519.verify (Bytes.of_string pinned_items_text)
       (Bytes.of_string (Result.get_ok (Cmd_cluster.of_hex signed.Control_release.signature)))
       (Bytes.of_string (Cmd_cluster.pubkey_of node_sk)));
  let other = Control_release.sign_with ~sk { items with Control_release.revokes = [] } r in
  Alcotest.(check bool) "other items, another signature" true (other.Control_release.signature <> signed.Control_release.signature);
  let doc = Control_release.serialize_with items signed in
  Alcotest.(check bool) "the document ends with its sig line" true
    (String.ends_with ~suffix:("sig " ^ signed.Control_release.signature ^ "\n") doc)

let test_deliver_flags () =
  with_tmpdir (fun d ->
    let ok = Filename.concat d "operator.key" in
    ignore (Cmd_cluster.run_keygen ~out_dir:d ~force:false ());
    let delivered = ref [] in
    let deliver cert = delivered := cert :: !delivered; Ok "delivered" in
    (match Cmd_cluster.run_cert ~name:"node-a" ~roles:"" ~flags:"" ~days:1 ~seconds:None ~trust_domain:"t"
             ~pool:"p" ~operator_key:ok ~node_key:None ~out_dir:d ~deliver () with
     | Ok _ -> Alcotest.fail "--deliver without --node-key was accepted (it would need the node's new secret key)"
     | Error e -> Alcotest.(check bool) "says why" true (String.length e > 0));
    Alcotest.(check int) "nothing delivered" 0 (List.length !delivered);
    ignore (Cmd_cluster.run_cert ~name:"node-a" ~roles:"" ~flags:"" ~days:1 ~seconds:None ~trust_domain:"t"
              ~pool:"p" ~operator_key:ok ~node_key:None ~out_dir:d ());
    let key = Filename.concat d "node-a.key" in
    (match Cmd_cluster.run_cert ~name:"node-a" ~roles:"" ~flags:"" ~days:2 ~seconds:None ~trust_domain:"t"
             ~pool:"p" ~operator_key:ok ~node_key:(Some key) ~out_dir:d ~deliver () with
     | Ok m -> Alcotest.(check string) "the delivery's answer" "delivered" m
     | Error e -> Alcotest.fail e);
    Alcotest.(check (list string)) "the certificate written is the one delivered"
      [ String.trim (Cmd_cluster.read_file (Filename.concat d "node-a.cert")) ] !delivered;
    (match Cmd_cluster.run_revoke ~serial:"abc" ~node:"" ~trust_domain:"t" ~pool:"p" ~operator_key:ok
             ~deliver:(fun tok -> Ok ("revoked " ^ tok)) () with
     | Ok m -> Alcotest.(check bool) "the token is delivered" true (String.length m > 8 && String.sub m 0 8 = "revoked ")
     | Error e -> Alcotest.fail e);
    (* the deploy key, as hex or as forge's base64 *)
    let hex = Filename.concat d "dk.hex" and b64 = Filename.concat d "dk.b64" in
    Cmd_cluster.write_file hex (Cmd_cluster.to_hex node_sk ^ "\n");
    Cmd_cluster.write_file b64 (Cmd_cluster.b64 node_sk ^ "\n");
    List.iter (fun p ->
        match Cmd_cluster.load_deploy_key (Some p) with
        | Ok k -> Alcotest.(check string) p (Cmd_cluster.to_hex node_sk) (Cmd_cluster.to_hex (Bytes.to_string k))
        | Error e -> Alcotest.fail e)
      [ hex; b64 ];
    (match Cmd_cluster.endpoints_of "127.0.0.1:7947,host:x" with
     | Ok _ -> Alcotest.fail "a bad endpoint was accepted"
     | Error _ -> ());
    match Cmd_cluster.endpoints_of "127.0.0.1:7947, h2:8000" with
    | Ok eps -> Alcotest.(check int) "two endpoints" 2 (List.length eps)
    | Error e -> Alcotest.fail e)

let test_control_roles () =
  let roles s agent candidate = Cmd_cluster.control_roles ~roles:s ~agent ~candidate in
  Alcotest.(check string) "unchanged without shortcuts" "App.Worker:offer"
    (roles "App.Worker:offer" false false);
  Alcotest.(check string) "agent grants initiate only" "Ctl.Agent:initiate"
    (roles "" true false);
  Alcotest.(check string) "candidate grants agent and control"
    "Ctl.Agent:initiate,Ctl.Control:offer" (roles "" false true);
  Alcotest.(check string) "preserves explicit roles without duplicate grants"
    "App.Worker:offer,Ctl.Agent:initiate,Ctl.Control:offer"
    (roles "App.Worker:offer,Ctl.Agent:initiate" true true)

(* ── HCR ABI 6: a release registers new functions ──────────────────────── *)

let contains s sub =
  let n = String.length s and k = String.length sub in
  let rec go i = i + k <= n && (String.sub s i k = sub || go (i + 1)) in
  go 0

let hex64 c = String.make 64 c

(** A previous build (what the nodes run: host_tick, shop, shop_phase) and a
    patch that adds the slot `may_choose_later`, called by shop_phase and a
    closure of shop (protocol_expand_contract's shape). The patch's bytes
    carry the __march_hcr_sigs table [so_declared_slots] reads. *)
let write_release_fixture d =
  let w name text = let p = Filename.concat d name in Cmd_cluster.write_file p text; p in
  let old_manifest =
    w "old.hcr_manifest"
      "# march-hcr-manifest v2\n# cas_hash c0\n# module_prefix App\n# slots host_tick,shop,shop_phase\n\
       host_tick h1 s callers: caps=\nshop s1 s callers:$lam1$apply caps=\n\
       shop_phase p1 s callers:$lam1$apply,host_tick caps=\n" in
  let new_manifest =
    w "p.so.hcr_manifest"
      "# march-hcr-manifest v2\n# cas_hash c1\n# module_prefix App\n\
       # slots host_tick,may_choose_later,shop,shop_phase\n\
       host_tick h1 s callers: caps=\nshop s1 s callers:$lam1$apply caps=\n\
       $lam1$apply l1 s callers:shop caps=\nshop_phase p1 s callers:$lam1$apply,host_tick caps=\n\
       may_choose_later m1 s callers:$lam1$apply,shop_phase caps=\n" in
  let src =
    w "p.c"
      (Printf.sprintf "long may_choose_later(void) { return 4; }\nconst char __march_hcr_sigs[] = \"%s\";\n"
         (String.concat "" (List.map (fun (n, c) -> n ^ " " ^ hex64 c ^ "\\n")
                              [ ("host_tick", '1'); ("shop", '2'); ("shop_phase", '3'); ("may_choose_later", '4') ]))) in
  let so = Filename.concat d "p.so" in
  if Sys.command (Printf.sprintf "cc -shared -fPIC -o %s %s" (Filename.quote so) (Filename.quote src)) <> 0 then
    Alcotest.fail "cc could not build the fixture patch";
  let schemas = w "old.schemas.json" "{}" in
  (old_manifest, new_manifest, so, schemas)

let test_release_registers () =
  with_tmpdir (fun d ->
    let (old_manifest, new_manifest, so, schemas) = write_release_fixture d in
    let manifest = match Cmd_deploy_hot.parse_manifest new_manifest with
      | Ok m -> m | Error e -> Alcotest.fail e in
    let (pk, sk) = March_ed25519.Ed25519.keygen () in
    let pubkey = March_ed25519.Ed25519.pk_to_base64 pk in
    let record ?new_slots sub =
      match Control_release.record_hot ~dir:(Filename.concat d sub) ~seq:7 ~sk ~pubkey ~old_manifest_path:old_manifest
              ~manifest ~so_path:so ~old_schemas_path:schemas ~new_schemas_path:(Filename.concat d "none.json")
              ?new_slots () with
      | Ok lines -> lines
      | Error e -> Alcotest.failf "record_hot: %s" e
    in
    let activates name lines =
      List.filter (fun l -> contains l (" ACTIVATE7 " ^ name ^ " ") || String.starts_with ~prefix:("ACTIVATE7 " ^ name ^ " ") l) lines in
    let lines = record "rec1" in
    Alcotest.(check (option string)) "the batch opens first" (Some "BEGIN_BATCH") (List.nth_opt lines 0);
    Alcotest.(check (option string)) "and commits last" (Some "COMMIT_BATCH") (List.nth_opt (List.rev lines) 0);
    List.iter (fun n ->
        Alcotest.(check int) (n ^ " has one ACTIVATE7 line") 1 (List.length (activates n lines)))
      [ "may_choose_later"; "shop"; "shop_phase" ];
    Alcotest.(check int) "and nothing else is activated" 5 (List.length lines);
    let lines = record ~new_slots:false "rec2" in
    Alcotest.(check int) "--no-new-slots: no line for may_choose_later" 0
      (List.length (activates "may_choose_later" lines));
    List.iter (fun n ->
        Alcotest.(check int) (n ^ " still carries it") 1 (List.length (activates n lines)))
      [ "shop"; "shop_phase" ])

let test_cluster_full_table () =
  let halted = { Cluster_deploy.head_seq = 7; head_digest = "abc"; state = "halted"; leader = "ctl-1";
                 decision = "step 1: HALTED on back-1: ERR slot_limit 1048576 1048576"; nodes = []; notes = [] } in
  match Cluster_deploy.follow ~env:"prod" ~poll:(fun () -> Ok halted) ~sleep:(fun _ -> ()) [] ~seq:7 ~timeout_s:5. with
  | Ok _ -> Alcotest.fail "a halted release reported success"
  | Error m ->
    List.iter (fun s -> if not (contains m s) then Alcotest.failf "expected %S in:\n%s" s m)
      [ "ERR slot_limit"; "Nothing was changed"; "--no-new-slots"; "forge deploy --compact --env prod" ]

let () =
  Alcotest.run "forge cluster"
    [ ("certificates",
       [ Alcotest.test_case "pinned vector matches stdlib/node_cert.march" `Quick test_pinned_vector;
         Alcotest.test_case "msgpack smallest forms" `Quick test_msgpack_forms;
         Alcotest.test_case "keygen / cert / revoke" `Quick test_keygen_cert_revoke;
         Alcotest.test_case "control role shortcuts" `Quick test_control_roles ]);
      ("delivery (step 12b)",
       [ Alcotest.test_case "certificate items in a release" `Quick test_release_items;
         Alcotest.test_case "--deliver: the node key, what is delivered, the deploy key" `Quick test_deliver_flags ]);
      ("new slots (HCR ABI 6)",
       [ Alcotest.test_case "a release registers through the recorder" `Quick test_release_registers;
         Alcotest.test_case "a full table on the cluster path" `Quick test_cluster_full_table ]) ]
