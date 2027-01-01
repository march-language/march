(* `forge hot-reload keygen`, `show-pubkey`, `use-key` and `init`: the March
   program (forge/march/cmd_hot_reload.march) against forge's OCaml code.

   Each version has a home of its own.  A new key is random, so the test first
   checks that what was printed is the public half of the key that was saved,
   and then compares the two with the key left out. *)

module E = March_ed25519.Ed25519

let ( // ) = Filename.concat
let q = Filename.quote
let read p = In_channel.with_open_bin p In_channel.input_all
let write p s = Out_channel.with_open_bin p (fun oc -> output_string oc s)
let has needle text = match Str.search_forward (Str.regexp_string needle) text 0 with _ -> true | exception Not_found -> false

let resolve var = match Sys.getenv_opt var with
  | Some b when Sys.file_exists b -> if Filename.is_relative b then Sys.getcwd () // b else b
  | _ -> Alcotest.failf "%s names no file" var

let versions () = [ ("ocaml", "off"); ("march", resolve "MARCH_TEST_FORGE_MARCH_BIN") ]

(* Run [args] in [home/cwd]; what it prints names the home as HOME. *)
let run ~home ~bin ?(cwd = ".") args =
  let status = Sys.command (Printf.sprintf "cd %s && umask 022 && env HOME=%s FORGE_MARCH_TRACE=1 FORGE_MARCH_BIN=%s %s hot-reload %s > %s/out 2> %s/err"
                              (q (home // cwd)) (q home) (q bin) (q (resolve "MARCH_TEST_FORGE_BIN")) args (q home) (q home)) in
  let clean s = Str.global_replace (Str.regexp_string home) "HOME" s in
  let err = read (home // "err") in
  if bin <> "off" && not (has "forge: running" err) then Alcotest.failf "%s: the March program did not run" args;
  (status, clean (read (home // "out")), clean (Str.global_replace (Str.regexp "^forge: running .*\n") "" err))

let with_homes f =
  let t = Filename.temp_dir "forge_hot_reload" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ q t))) (fun () ->
      List.map (fun (name, bin) -> let home = t // name in Unix.mkdir home 0o755; f ~home ~bin) (versions ()))

let triple = Alcotest.(triple int string string)
let same what = function
  | [ a; b ] -> Alcotest.check triple what a b; a
  | _ -> assert false

(* The file holds a key that works and that only its owner can read; the
   text, with the public key it has to name left out. *)
let without_key ~home file (status, out, err) =
  let path = home // ".march" // file in
  Alcotest.(check int) (file ^ ": its mode") 0o600 ((Unix.stat path).Unix.st_perm);
  Alcotest.(check int) "the directory's mode" 0o700 ((Unix.stat (home // ".march")).Unix.st_perm);
  let text = read path in
  let key = match String.length text, March_forge.Cmd_hot_reload.b64_decode_raw (String.trim text) with
    | 89, Some b -> Bytes.sub b 0 64
    | n, _ -> Alcotest.failf "%s holds %d bytes: %s" file n text in
  let pk = Bytes.sub key 32 32 in
  Alcotest.(check bool) "the key signs, and its public half verifies" true (E.verify (Bytes.of_string "x") (E.sign_str "x" key) pk);
  let b64 = E.pk_to_base64 pk and hex = E.pk_to_hex pk in
  if not (has b64 out && has hex out) then Alcotest.failf "the public key is not in\n%s" out;
  (status, Str.global_replace (Str.regexp_string hex) "HEX" (Str.global_replace (Str.regexp_string b64) "B64" out), err)

let test_keys () =
  let first = Hashtbl.create 2 in
  let steps ~home ~bin =
    let run = run ~home ~bin in
    let none = run "show-pubkey" in
    let made = without_key ~home "ed25519_secret.key" (run "keygen") in
    Hashtbl.replace first home (read (home // ".march/ed25519_secret.key"));
    let shown = without_key ~home "ed25519_secret.key" (run "show-pubkey") in
    let second = without_key ~home "ed25519_secret_v2.key" (run "keygen --rotate") in
    (* Names that are no version, and one far ahead. *)
    List.iter (fun n -> write (home // ".march" // n) "") [ "ed25519_secret_vx.key"; "ed25519_secret_v.key"; "ed25519_secret_v7.key"; "ed25519_secret_v99"; "other_v50.key" ];
    let eighth = without_key ~home "ed25519_secret_v8.key" (run "keygen --rotate") in
    (* The copy is closed even when the file it replaces was open. *)
    Unix.chmod (home // ".march/ed25519_secret.key") 0o644;
    let used = run ("use-key " ^ q (home // ".march/ed25519_secret_v8.key")) in
    Alcotest.(check string) "the key in use" (read (home // ".march/ed25519_secret_v8.key")) (read (home // ".march/ed25519_secret.key"));
    let now = without_key ~home "ed25519_secret.key" (run "show-pubkey") in
    Unix.chmod (home // ".march/ed25519_secret.key") 0o644;
    let again = without_key ~home "ed25519_secret.key" (run "keygen") in
    if read (home // ".march/ed25519_secret.key") = Hashtbl.find first home then Alcotest.fail "the same key twice";
    [ none; made; shown; second; eighth; used; now; again ] in
  match with_homes steps with
  | [ a; b ] ->
    List.iter2 (fun x y -> ignore (same "the key commands" [ x; y ])) a b;
    Alcotest.(check (list int)) "how they ended" [ 1; 0; 0; 0; 0; 0; 0; 0 ] (List.map (fun (s, _, _) -> s) a)
  | _ -> assert false

let test_bad_keys () =
  let case (what, text, want) =
    let results = with_homes (fun ~home ~bin ->
        Option.iter (write (home // "k")) text;
        let r = run ~home ~bin "use-key k" in
        Alcotest.(check bool) (what ^ ": no key is installed") false (Sys.file_exists (home // ".march/ed25519_secret.key"));
        Option.iter (fun t -> Unix.mkdir (home // ".march") 0o700; write (home // ".march/ed25519_secret.key") t) text;
        let s = run ~home ~bin "show-pubkey" in
        (r, s)) in
    let (status, _, err) = same what (List.map fst results) in
    ignore (same (what ^ ", shown") (List.map snd results));
    if status <> 1 || not (has want err) then Alcotest.failf "%s: status %d, %s" what status err in
  List.iter case [ ("no file", None, "key file not found: k"); ("empty", Some "", "too short"); ("short", Some "AAAA\n", "too short");
                   ("not base64", Some (String.make 88 '!'), "corrupt"); ("a length that cannot be", Some "AAAAA\n", "corrupt");
                   ("the key on the second line", Some ("\n" ^ String.make 88 'A'), "too short") ]

(* A history with ties, a name that needs its capital, files in directories,
   a deleted one and one that is no March file. *)
let test_init () =
  let setup = String.concat " && "
      [ "git init -q p"; "cd p"; "git config user.email t@example.com"; "git config user.name t"; "git config commit.gpgsign false"; "mkdir -p lib/deep";
        "for f in zeta alpha lib/router lib/deep/store _odd gone a_module_with_a_name_longer_than_forty_bytes; do echo 0 > $f.march; done"; "echo 0 > notes.txt"; "git add ."; "git commit -qm start";
        "for i in 1 2 3 4; do for f in lib/router notes; do echo $i > $f.march; done; echo $i > notes.txt; [ $i -gt 1 ] || echo $i > zeta.march; [ $i -gt 1 ] || echo $i > alpha.march; \
         [ $i -gt 3 ] || echo $i > lib/deep/store.march; [ $i -gt 2 ] || echo $i > _odd.march; [ $i -gt 2 ] || echo $i > a_module_with_a_name_longer_than_forty_bytes.march; git add .; git commit -qm c$i; done"; "git rm -q gone.march"; "git commit -qm gone" ] in
  let results = with_homes (fun ~home ~bin ->
      if Sys.command (Printf.sprintf "cd %s && ( %s ) > setup.log 2>&1" (q home) setup) <> 0 then Alcotest.failf "setup:\n%s" (read (home // "setup.log"));
      let run = run ~home ~bin in
      [ run ~cwd:"p" "init"; run ~cwd:"p" "init --threshold 1"; run ~cwd:"p" "init --threshold 9 --lookback 5"; run ~cwd:"p" "init --threshold 2"; run "init" ]) in
  match results with
  | [ a; b ] ->
    List.iteri (fun i x -> ignore (same (Printf.sprintf "init %d" i) [ x; List.nth b i ])) a;
    let out i = let (_, o, _) = List.nth a i in o in
    List.iter (fun (i, want) -> if not (has want (out i)) then Alcotest.failf "no %S in\n%s" want (out i))
      [ (0, "Modules changed 0-2 times (suggest excluding):\n  Alpha                                    (1 commit)\n  Zeta"); (0, "Modules changed 3+ times (keep reloadable):\n  Router                                   (4 commits)");
        (0, "exclude = [\"Alpha\", \"Zeta\", \"A_module_with_a_name_longer_than_forty_bytes\", \"_odd\"]"); (4, "nothing to suggest") ];
    if has "exclude" (out 1) then Alcotest.fail "nothing is below a threshold of 1"
  | _ -> assert false

let () =
  let case name f = Alcotest.test_case name `Quick f in
  Alcotest.run "hot-reload-march" [ ("commands", [ case "make, show, rotate and use a key" test_keys; case "key files that are none" test_bad_keys; case "init reads the history" test_init ]) ]
