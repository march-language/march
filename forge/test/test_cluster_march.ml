(* `forge cluster keygen`, `cert` and `revoke`: the March program
   (forge/march/cmd_cluster.march) against forge's OCaml code.

   What they sign has the time and a random serial in it.  So the test takes
   those from what was printed, makes the certificate again with
   [Cmd_cluster]'s functions, and wants the same bytes from both versions. *)

module C = March_forge.Cmd_cluster

let ( // ) = Filename.concat
let q = Filename.quote
let read p = In_channel.with_open_bin p In_channel.input_all
let write p s = Out_channel.with_open_bin p (fun oc -> output_string oc s)
let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false
let sub pat by s = Str.global_replace (Str.regexp pat) by s

let resolve var = match Sys.getenv_opt var with
  | Some b when Sys.file_exists b -> if Filename.is_relative b then Sys.getcwd () // b else b
  | _ -> Alcotest.failf "%s names no file" var

let run ~dir ~bin args =
  let status = Sys.command (Printf.sprintf "cd %s && umask 022 && env FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s %s cluster %s > out 2> err"
                              (q dir) (q bin) (q (resolve "MARCH_TEST_FORGE_BIN")) args) in
  let err = read (dir // "err") in
  if bin <> "off" && not (has "forge: running" err) then Alcotest.failf "%s: the March program did not run" args;
  (status, read (dir // "out"), sub "^forge: running .*\n" "" err)

let both f =
  let t = Filename.temp_dir "forge_cluster_march" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ q t))) (fun () ->
      let one name bin = let dir = t // name in Unix.mkdir dir 0o755; Unix.mkdir (dir // "d") 0o755; f ~run:(run ~dir ~bin) ~dir in
      let a = one "ocaml" "off" in
      (a, one "march" (resolve "MARCH_TEST_FORGE_MARCH_BIN")))

let check what (a, b) = Alcotest.(check (triple int string string)) what a b
let mode p = (Unix.stat p).Unix.st_perm
let key_in p = match C.load_secret_key p with Ok k -> k | Error e -> Alcotest.fail e
let seed c = C.to_hex (Bytes.to_string (March_ed25519.Ed25519.seed_keypair (Bytes.make 32 c))) ^ "\n"

let test_keygen () =
  check "keygen" (both (fun ~run ~dir ->
      let _, out, _ as first = run "keygen --out d" in
      let key = key_in (dir // "d/operator.key") in
      let pk = C.to_hex (C.pubkey_of key) in
      Alcotest.(check string) "operator.pub" (pk ^ "\n") (read (dir // "d/operator.pub"));
      Alcotest.(check (pair int int)) "the modes" (0o600, 0o644) (mode (dir // "d/operator.key"), mode (dir // "d/operator.pub"));
      let (status, _, err) = run "keygen --out d" in
      if status <> 1 || not (has "pass --force" err) then Alcotest.failf "a second key: %d %s" status err;
      Alcotest.(check bool) "the key is kept" true (key = key_in (dir // "d/operator.key"));
      Unix.chmod (dir // "d/operator.key") 0o644;
      let (status, _, _) = run "keygen --out d --force" in
      Alcotest.(check (pair int int)) "forced, and closed" (0, 0o600) (status, mode (dir // "d/operator.key"));
      if key = key_in (dir // "d/operator.key") then Alcotest.fail "the same key again";
      if not (has pk out) then Alcotest.failf "no public key in %s" out;
      let (_, o, e) = first in (status, sub pk "PK" o, e ^ err)));
  check "no such directory" (both (fun ~run ~dir:_ -> run "keygen --out nowhere"))

(* The certificate that was asked for, with the serial and the end that were
   printed. *)
let test_cert () =
  let case ?(domain = "cluster.local") ?(pool = "default") ?(roles = []) ?(flags = []) ?(renew = false) ~lasts name args =
    check args (both (fun ~run ~dir ->
        write (dir // "operator.key") (seed 'o'); write (dir // "node.key") (seed 'n');
        let before = Unix.gettimeofday () in
        let status, out, err = run ("cert " ^ args) in
        if status <> 0 then Alcotest.failf "%s: %d %s" args status err;
        let line k = List.find_map (fun l -> match String.split_on_char ' ' l with w :: v :: _ when w = k -> Some v | _ -> None) (String.split_on_char '\n' out) in
        let serial = Option.get (line "serial") and until = int_of_string (Option.get (line "not_after")) in
        let issued = Scanf.sscanf serial "%f-%[0-9a-f]%!" (fun ms hex -> Alcotest.(check int) "the serial's random part" 32 (String.length hex); ms /. 1000.) in
        if issued < before -. 1. || issued > Unix.gettimeofday () +. 1. then Alcotest.failf "issued at %f" issued;
        if abs (until - (int_of_float issued + lasts)) > 1 then Alcotest.failf "%s: it ends %d s after it was issued" args (until - int_of_float issued);
        let op = key_in (dir // "operator.key") in
        let node_file = dir // "d" // (name ^ ".key") in
        let key = if renew then key_in (dir // "node.key") else key_in node_file in
        if renew then Alcotest.(check bool) "no new key" false (Sys.file_exists node_file)
        else Alcotest.(check int) "the key's mode" 0o600 (mode node_file);
        let body = C.cert_body ~node:(C.node_uri ~trust_domain:domain ~pool name) ~roles ~flags ~not_after:until
            ~issuer:(C.issuer_uri ~trust_domain:domain (C.pubkey_of op)) ~pubkey_hex:(C.to_hex (C.pubkey_of key)) ~serial in
        Alcotest.(check string) (args ^ ": the certificate") (C.b64 (C.mp (C.Arr [ C.Bin body; C.Bin (C.sign op body) ])) ^ "\n") (read (dir // "d" // (name ^ ".cert")));
        (status, sub (Str.quote serial) "SERIAL" (sub (string_of_int until) "END" out), err))) in
  case ~lasts:(90 * 86400) "web-1" "web-1 --out d";
  case ~lasts:5 ~renew:true "web-1" "web-1 --out d --seconds 5 --node-key node.key";
  case ~lasts:(-60) "n" "n --out d --seconds=-60";
  case ~lasts:86400 ~domain:"example.org" ~pool:"back" ~roles:[ "A.B:offer"; "C.D:initiate"; "Ctl.Agent:initiate"; "Ctl.Control:offer" ] ~flags:[ "raw_send"; "x" ] "n"
    "n --out d --days 1 --trust-domain example.org --pool back --roles ' A.B:offer,, C.D:initiate' --flags raw_send,x --control-candidate";
  (* Long enough for every length the encoding has a header for. *)
  let many = List.init 20 (fun i -> Printf.sprintf "Proto%d.%s:offer" i (String.make (10 * i) 'r')) in
  case ~lasts:(90 * 86400) ~domain:(String.make 300 'd') ~roles:many "n" (Printf.sprintf "n --out d --trust-domain %s --roles %s" (String.make 300 'd') (String.concat "," many))

let test_revoke () =
  let case ?(node = "") ?(serial = "") args =
    check args (both (fun ~run ~dir ->
        write (dir // "operator.key") (seed 'o');
        let before = int_of_float (Unix.time ()) in
        let status, out, err = run ("revoke " ^ args) in
        let op = key_in (dir // "operator.key") in
        let token at = let body = C.mp (C.Arr [ C.Str "march-revocation-v1"; C.Str node; C.Str serial; C.Int at ]) in C.b64 (C.mp (C.Arr [ C.Bin body; C.Bin (C.sign op body) ])) ^ "\n" in
        let rec made at = at <= int_of_float (Unix.time ()) && (token at = out || made (at + 1)) in
        if not (made (before - 1)) then Alcotest.failf "%s: another token: %s%s" args out err;
        (status, "TOKEN", err))) in
  case ~serial:"12-ab" "--serial 12-ab";
  case ~node:"spiffe://cluster.local/pool/default/node/n1" "--node n1";
  case ~node:"spiffe://x/pool/p/node/n1" ~serial:"s" "--node spiffe://x/pool/p/node/n1 --serial s --pool other";
  case ~node:"spiffe://t/pool/p/node/spiffe://" "--node spiffe:// --pool p --trust-domain t"

let test_refused () =
  let case (args, want) =
    let (_, _, err), _ as r = both (fun ~run ~dir ->
        List.iter (fun (f, t) -> write (dir // f) t) [ ("operator.key", seed 'o'); ("short", "abcd\n"); ("odd", "abc\n"); ("text", "zz\n"); ("empty", "") ];
        run args) in
    check args r;
    if not (has want err) then Alcotest.failf "%s: no %S in %s" args want err in
  List.iter case
    [ ("cert n --roles A.B", "expected Proto.Role:offer"); ("cert n --roles 'A:offer,B:Offer'", "role \"B:Offer\""); ("cert n --roles 'caf\xc3\xa9:x'", "caf\\195\\169");
      ("cert a/b", "contain no '/'"); ("cert ''", "non-empty"); ("cert n --operator-key gone", "cannot read gone: gone: No such file or directory");
      ("cert n --operator-key short", "got 2 bytes"); ("cert n --operator-key odd", "odd: odd-length hex"); ("cert n --operator-key text", "text: not hex");
      ("cert n --operator-key empty", "got 0 bytes"); ("cert n --node-key gone", "cannot read gone"); ("cert n --out nowhere", "No such file or directory");
      ("revoke", "give --serial or --node"); ("revoke --node n --operator-key gone", "cannot read gone") ]

let () =
  let case name f = Alcotest.test_case name `Quick f in
  Alcotest.run "cluster-march" [ ("commands", [ case "keygen" test_keygen; case "cert" test_cert; case "revoke" test_revoke; case "what is refused" test_refused ]) ]
