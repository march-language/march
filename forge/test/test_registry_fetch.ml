(** The registry client as forge uses it: kept between runs
    ([Registry_binary]), and fetching a list over one HTTP/2 connection
    ([Registry_query.fetch_many], [Dep_refetch.prefetch]).

    Runs the real client, compiled by the just-built compiler, against
    registry_fixture.py, a scripted TLS server, under a private HOME. Needs
    python3 and the openssl command, and is skipped without them. *)

open March_forge
module RQ = Registry_query
module RB = Registry_binary

let tmp = Filename.temp_dir "forge_registry_fetch_" ""
let at name = Filename.concat tmp name

let read_file p = In_channel.with_open_bin p In_channel.input_all

let have cmd = Sys.command (Printf.sprintf "command -v %s >/dev/null 2>&1" cmd) = 0

let ok what = function Ok v -> v | Error e -> Alcotest.failf "%s: %s" what e

(* ------------------------------------------------------------- the server *)

(** Run [f base log] with the fixture serving in [mode]; [log ()] is the
    requests it has seen, one per line. *)
let with_server mode f =
  let log = at (mode ^ ".log") in
  Out_channel.with_open_bin log (fun _ -> ());
  let r, w = Unix.pipe ~cloexec:true () in
  let pid =
    Unix.create_process "python3"
      [| "python3"; Sys.getenv "REGISTRY_FIXTURE"; at "cert.pem"; at "key.pem"; log; mode |]
      Unix.stdin w Unix.stderr in
  Unix.close w;
  let ic = Unix.in_channel_of_descr r in
  Fun.protect
    ~finally:(fun () ->
        (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
        ignore (Unix.waitpid [] pid);
        close_in_noerr ic)
    (fun () ->
       let port = String.trim (input_line ic) in
       f ("https://localhost:" ^ port)
         (fun () -> List.filter (( <> ) "") (String.split_on_char '\n' (read_file log))))

let count line log = List.length (List.filter (( = ) line) log)

(* ---------------------------------------------------------------- the client *)

let client () = ok "client" (RB.get ())

let test_kept () =
  RB.ready := None;
  let first = client () in
  let made = (Unix.stat first).Unix.st_ino in
  RB.ready := None;
  Alcotest.(check string) "same path" first (client ());
  Alcotest.(check int) "not compiled again" made (Unix.stat first).Unix.st_ino;
  Alcotest.(check (list string)) "nothing else left there" [ Filename.basename first ]
    (Array.to_list (Sys.readdir (RB.dir ())))

let test_broken_is_replaced () =
  let path = client () in
  Sys.remove path;
  Out_channel.with_open_bin path (fun oc -> output_string oc "#!/bin/sh\nexit 1\n");
  Unix.chmod path 0o700;
  RB.ready := None;
  Alcotest.(check string) "same path" path (client ());
  Alcotest.(check bool) "works again" true (RB.works path)

let get url path = { RQ.meth = "GET"; url = url ^ path; out = Some (at (Filename.basename path)) }

let fetch reqs =
  List.iter (fun r -> Option.iter RB.remove r.RQ.out) reqs;
  RQ.fetch_many ~binary:(client ()) reqs

let status = Alcotest.(list (option int))

let test_encodings () =
  with_server "h2" (fun url log ->
      let bodies = [ "/plain"; "/early-and-trailers"; "/padded"; "/continued" ] in
      let long = "/" ^ String.make 300 'x' in
      let reqs =
        List.map (get url) (bodies @ [ "/huffman302"; "/huffman429"; "/plain503" ])
        @ [ { RQ.meth = "GET"; url = url ^ long; out = None } ] in
      Alcotest.check status "every status read"
        [ Some 200; Some 200; Some 200; Some 200; Some 302; Some 429; Some 503; Some 200 ]
        (fetch reqs);
      List.iter (fun p ->
          Alcotest.(check string) p ("body of " ^ p) (read_file (at (Filename.basename p))))
        bodies;
      Alcotest.(check bool) "an error's body is not written" false
        (Sys.file_exists (at "plain503"));
      let log = log () in
      Alcotest.(check bool) "all over HTTP/2" true
        (List.for_all (String.starts_with ~prefix:"h2 ") log);
      Alcotest.(check int) "long path intact" 1 (count ("h2 GET " ^ long) log);
      Alcotest.(check int) "ping answered" 1 (count "h2 PONG pingpong" log))

let test_reset_is_asked_again () =
  with_server "h2" (fun url log ->
      Alcotest.check status "answered" [ Some 200; Some 200 ]
        (fetch [ get url "/reset"; get url "/plain" ]);
      Alcotest.(check int) "over HTTP/1.1" 1 (count "h1 GET /reset" (log ()));
      Alcotest.(check int) "only that one" 0 (count "h1 GET /plain" (log ())))

(* The third request gets half a body, and the fourth and fifth nothing. *)
let test_cut_connection () =
  with_server "cut" (fun url log ->
      let post p = { RQ.meth = "POST"; url = url ^ p; out = None } in
      let reqs = List.map (get url) [ "/a"; "/b"; "/c"; "/d" ] @ [ post "/e" ] in
      Alcotest.check status "GETs answered, the POST not repeated"
        [ Some 200; Some 200; Some 200; Some 200; None ] (fetch reqs);
      Alcotest.(check string) "whole body, not the half" "body of /c" (read_file (at "c"));
      Alcotest.(check int) "no second POST" 0 (count "h1 POST /e" (log ())))

let test_h1_only () =
  with_server "h1" (fun url log ->
      Alcotest.check status "answered" [ Some 200; Some 200 ]
        (fetch [ get url "/a"; get url "/b" ]);
      Alcotest.(check (list string)) "over HTTP/1.1" [ "h1 GET /a"; "h1 GET /b" ]
        (List.sort compare (log ())))

let test_many () =
  with_server "h2" (fun url log ->
      let reqs = List.init 130 (fun i -> get url (Printf.sprintf "/n%d" i)) in
      Alcotest.(check int) "all answered" 130
        (List.length (List.filter (( = ) (Some 200)) (fetch reqs)));
      Alcotest.(check string) "each its own" "body of /n129" (read_file (at "n129"));
      Alcotest.(check int) "none over HTTP/1.1" 0
        (List.length (List.filter (String.starts_with ~prefix:"h1") (log ()))))

let test_no_server () =
  Alcotest.check status "no answer, no exception" [ None ]
    (fetch [ get "https://localhost:1" "/a" ])

(* --------------------------------------------------------------- as deps use it *)

let install url names =
  Offline_deps.rm_rf (Tarball_cache.cache_dir ());
  let binary = client () in
  RQ.prefetch_versions ~binary ~registry:url names;
  let sums =
    List.map (fun n ->
        match ok n (RQ.available_versions ~binary ~registry:url n) with
        | [ v ] -> (n, v.RQ.rv_version, v.RQ.rv_checksum)
        | _ -> Alcotest.failf "%s: one version expected" n) names in
  let prefetched = Dep_refetch.prefetch ~binary ~base:url sums in
  List.iter (fun (name, vstr, expected_cs) ->
      ignore (ok name (Dep_refetch.cached_or_download ~prefetched ~binary ~base:url
                         ~name ~vstr ~expected_cs ()))) sums;
  prefetched

let test_install () =
  with_server "h2" (fun url log ->
      let done_ = install url [ "pkga"; "pkgb" ] in
      Alcotest.(check int) "both prefetched" 2 (List.length done_);
      let log = log () in
      List.iter (fun n ->
          let base = "/api/v1/packages/" ^ n in
          Alcotest.(check int) (n ^ " looked up once") 1 (count ("h2 GET " ^ base) log);
          Alcotest.(check int) (n ^ " counted once") 1
            (count ("h2 POST " ^ base ^ "/releases/1.0.0/downloads") log);
          Alcotest.(check int) (n ^ " not from the counted URL") 0
            (count ("h1 GET " ^ base ^ "/releases/1.0.0/download") log))
        [ "pkga"; "pkgb" ])

let test_install_old_registry () =
  with_server "old" (fun url log ->
      Alcotest.(check int) "none prefetched" 0 (List.length (install url [ "pkga" ]));
      Alcotest.(check int) "from the counted URL" 1
        (count "h1 GET /api/v1/packages/pkga/releases/1.0.0/download" (log ())))

let test_wrong_bytes_are_not_kept () =
  with_server "h2" (fun url _log ->
      Offline_deps.rm_rf (Tarball_cache.cache_dir ());
      let binary = client () in
      let wrong = String.make 64 'a' in
      Alcotest.(check int) "refused" 0
        (List.length (Dep_refetch.prefetch ~binary ~base:url [ ("other", "1.0.0", wrong) ]));
      Alcotest.(check bool) "not cached" true (Tarball_cache.lookup wrong = Tarball_cache.Miss))

(* ------------------------------------------------------- what publish packs *)

(** `forge publish` must not pack macOS AppleDouble `._*` entries: GNU tar on
    Linux extracts them as files, which changed the package's tree per
    platform (ForgePM/forgepm#107). The client's "pack" action builds the same
    tarball publish uploads. A wrapper `tar`, first on PATH, records its
    environment and arguments and then runs the real one.

    Checked here: tar is started with COPYFILE_DISABLE=1 (what stops macOS
    tar writing the entries) and `--exclude=._*`, and `._*` files that are
    really on disk are left out. Not checked: macOS tar itself, which only a
    macOS run can show. *)
let test_pack_no_appledouble () =
  let pkg = at "packme" in
  let put rel text =
    let p = Filename.concat pkg rel in
    ignore (Sys.command ("mkdir -p " ^ Filename.quote (Filename.dirname p)));
    Out_channel.with_open_bin p (fun oc -> output_string oc text) in
  put "forge.toml" "[package]\nname = \"packme\"\nversion = \"1.0.0\"\n";
  put "README.md" "# packme\n";
  put "lib/packme.march" "mod Packme do end\n";
  put "lib/a._b.march" "mod AB do end\n";
  List.iter (fun rel -> put rel "\x00\x05\x16\x07\x00\x02\x00\x00")
    [ "._README.md"; "._lib"; "lib/._packme.march" ];
  let real_tar =
    let ic = Unix.open_process_in "command -v tar" in
    let p = String.trim (input_line ic) in
    ignore (Unix.close_process_in ic); p in
  let wrap = at "tarwrap" and seen = at "tar.seen" in
  Unix.mkdir wrap 0o755;
  Out_channel.with_open_bin (Filename.concat wrap "tar") (fun oc ->
      Printf.fprintf oc
        "#!/bin/sh\necho \"COPYFILE_DISABLE=${COPYFILE_DISABLE-unset}\" > %s\n\
         for a in \"$@\"; do echo \"arg $a\" >> %s; done\nexec %s \"$@\"\n"
        (Filename.quote seen) (Filename.quote seen) (Filename.quote real_tar));
  Unix.chmod (Filename.concat wrap "tar") 0o755;
  let out = at "packme.tar.gz" in
  let rc =
    Sys.command
      (Printf.sprintf
         "env -u COPYFILE_DISABLE PATH=%s FORGE_ACTION=pack FORGE_PKG_DIR=%s FORGE_OUT=%s %s \
          >/dev/null </dev/null"
         (Filename.quote (wrap ^ ":" ^ Sys.getenv "PATH"))
         (Filename.quote pkg) (Filename.quote out) (Filename.quote (client ()))) in
  Alcotest.(check int) "pack exits 0" 0 rc;
  let seen = String.split_on_char '\n' (read_file seen) in
  Alcotest.(check bool) "tar ran with COPYFILE_DISABLE=1" true
    (List.mem "COPYFILE_DISABLE=1" seen);
  Alcotest.(check bool) "tar was given --exclude=._*" true (List.mem "arg --exclude=._*" seen);
  let listing = at "packme.list" in
  Alcotest.(check int) "tarball lists" 0
    (Sys.command (Printf.sprintf "%s tzf %s > %s" (Filename.quote real_tar)
                    (Filename.quote out) (Filename.quote listing)));
  let files =
    String.split_on_char '\n' (read_file listing)
    |> List.filter (fun l -> l <> "" && not (String.ends_with ~suffix:"/" l))
    |> List.sort compare in
  Alcotest.(check (list string)) "no ._ entry; a._b.march kept"
    [ "packme/README.md"; "packme/forge.toml"; "packme/lib/a._b.march";
      "packme/lib/packme.march" ] files

let () =
  if not (have "python3" && have "openssl") then
    print_endline "skipped: needs python3 and openssl"
  else begin
    Unix.putenv "HOME" tmp;
    (* dune's %{bin:march} is bin/main.exe, so its directory has no [march]:
       link it under that name, or PATH finds an installed compiler or none. *)
    Option.iter (fun m ->
        let bin = at "bin" in
        Unix.mkdir bin 0o755;
        Unix.symlink (Unix.realpath m) (Filename.concat bin "march");
        Unix.putenv "PATH" (bin ^ ":" ^ Sys.getenv "PATH"))
      (Sys.getenv_opt "MARCH_TEST_BIN");
    List.iter (fun (var, given) ->
        Option.iter (fun d -> Unix.putenv var (Unix.realpath d)) (Sys.getenv_opt given))
      [ ("MARCH_STDLIB", "MARCH_TEST_STDLIB_DIR");
        ("MARCH_RUNTIME_DIR", "MARCH_TEST_RUNTIME_DIR") ];
    let rc =
      Sys.command
        (Printf.sprintf
           "openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost \
            -addext subjectAltName=DNS:localhost -keyout %s -out %s 2>/dev/null"
           (Filename.quote (at "key.pem")) (Filename.quote (at "cert.pem"))) in
    if rc <> 0 then failwith "openssl req failed";
    (* What the client's TLS trusts. *)
    Unix.putenv "SSL_CERT_FILE" (at "cert.pem");
    at_exit (fun () -> Offline_deps.rm_rf tmp);
    let case name f = Alcotest.test_case name `Quick f in
    Alcotest.run ~and_exit:true "registry fetch"
      [ ("publish tarball",
         [ case "no AppleDouble entries; COPYFILE_DISABLE=1" test_pack_no_appledouble ]);
        ("kept client",
         [ case "compiled once" test_kept;
           case "replaced when it no longer runs" test_broken_is_replaced ]);
        ("fetch_many",
         [ case "status encodings and framing" test_encodings;
           case "a reset request is asked again" test_reset_is_asked_again;
           case "a connection cut part-way" test_cut_connection;
           case "a server without HTTP/2" test_h1_only;
           case "more than fit at once" test_many;
           case "no server" test_no_server ]);
        ("installing",
         [ case "one lookup, one count each" test_install;
           case "a registry without the new URLs" test_install_old_registry;
           case "wrong bytes are not kept" test_wrong_bytes_are_not_kept ]) ]
  end
