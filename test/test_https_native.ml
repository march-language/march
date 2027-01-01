(** End-to-end tests for HTTPS in the COMPILED March HTTP server.

    Same rules as test_http_native.ml (whose harness this reuses): compiled
    at --opt 2, many requests per server, assertions on bodies, an explicit
    liveness check, every wait bounded, and the only skip a missing
    toolchain (compile_march_or_skip). The TLS client is the [openssl] CLI;
    without it the HTTPS cases fail loudly rather than skip, since every CI
    image and dev machine that builds the runtime has it.

    Design: specs/2026-11-05-https-server-design.md.
    Plan:   specs/plans/2026-11-06-https-server-plan.md. *)

open Test_helpers

(* ── Compiling and running one-shot programs ───────────────────────────── *)

let fresh_dir slug =
  let tmp = Filename.temp_file ("march_https_e2e_" ^ slug) "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  tmp

(** Compile [src] at --opt 2; [None] only when the toolchain is absent. *)
let compile_src ~slug src =
  let dir = fresh_dir slug in
  let path = Filename.concat dir "prog.march" in
  let oc = open_out path in
  output_string oc src;
  close_out oc;
  let bin = Filename.concat dir "prog" in
  let cmd_prefix = Printf.sprintf "cd %s &&" (Filename.quote (march_project_root ())) in
  match compile_march_or_skip ~cmd_prefix ~extra_args:"--opt 2"
          ~main_exe:(find_main_exe ()) ~bin ~src:path () with
  | None -> None
  | Some bin -> Some (dir, bin)

(** Run [argv] with [env] added, stdout and stderr together into one file;
    kill it after [timeout] seconds. *)
let run_capture ?(env = [||]) ~timeout argv =
  let out = Filename.temp_file "march_https_run" ".out" in
  let fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
  let pid =
    Unix.create_process_env argv.(0) argv (Array.append (Unix.environment ()) env)
      Unix.stdin fd fd in
  Unix.close fd;
  let deadline = Unix.gettimeofday () +. timeout in
  let rec wait () =
    match Unix.waitpid [ Unix.WNOHANG ] pid with
    | 0, _ ->
      if Unix.gettimeofday () >= deadline then begin
        (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
        ignore (Unix.waitpid [] pid);
        `Timeout
      end else (Unix.sleepf 0.05; wait ())
    | _, Unix.WEXITED rc -> `Exited rc
    | _, Unix.WSIGNALED s -> `Signaled s
    | _, Unix.WSTOPPED s -> `Signaled s
  in
  let st = wait () in
  let text = read_file_contents out in
  (try Sys.remove out with Sys_error _ -> ());
  (st, text)

let contains hay needle = Test_http_native.find_from hay needle 0 <> None

let show_status = function
  | `Exited rc -> Printf.sprintf "exited %d" rc
  | `Signaled s -> Printf.sprintf "killed by signal %d" s
  | `Timeout -> "timed out"

let port_refuses port =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> try Unix.close s with _ -> ()) (fun () ->
    match Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, port)) with
    | () -> false
    | exception Unix.Unix_error _ -> true)

(* ── config_errors ─────────────────────────────────────────────────────── *)

let config_src = {|mod HttpsConfigProbe do
  needs IO.Console
  needs IO.NetListen
  needs IO.NetConnect.TLS

  fn show(r) do
    match r do
    Ok(_) -> "Ok"
    Err(e) -> "Err(" ++ e ++ ")"
    end
  end

  fn main() needs IO.Console, IO.NetListen, IO.NetConnect.TLS do
    println("reload: " ++ show(http_server_reload_tls(0, "a", "b")))
    println("configure: " ++ show(http_server_tls_configure(0, "/nonexistent.pem", "/nonexistent.key", 0, 0)))
    let conn = HttpServer.test_conn(:get, "/", Nil, "")
    println("scheme: " ++ HttpServer.scheme(conn))
    println("protocol: " ++ HttpServer.http_version(conn))
  end
end
|}

let test_config_errors () =
  match compile_src ~slug:"config" config_src with
  | None -> ()
  | Some (_, bin) ->
    let st, out = run_capture ~timeout:20. [| bin |] in
    if st <> `Exited 0 then
      Alcotest.failf "config probe %s:\n%s" (show_status st) out;
    let expect s =
      if not (contains out s) then Alcotest.failf "expected %S in:\n%s" s out in
    expect "reload: Err(reload_tls: no TLS server is configured)";
    expect "configure: Err(";
    expect "/nonexistent.pem";
    expect "scheme: http";
    expect "protocol: HTTP/1.1"

(* ── importers keep their needs ────────────────────────────────────────── *)

(* A module that imports HttpServer must declare every module-level `needs`
   HttpServer declares wherever the checker cannot narrow the import's demand
   to the names used (import_cap_missing; reproduced with Bastion 0.3.1's
   modules on MARCH_LIB_PATH, which is how forge builds forgepm). Bastion and
   forgepm declare only IO.NetListen for it, and the design's anti-goal is
   that they compile unchanged, so HTTPS adds no module-level `needs` to
   HttpServer: reload_tls is classified IO.NetListen, and acme_webroot (the
   one file reader) lives in HttpAcme. *)
let test_importer_needs_unchanged () =
  let src = read_file_contents (Filename.concat (march_project_root ()) "stdlib/http_server.march") in
  let needs =
    String.split_on_char '\n' src
    |> List.filter_map (fun l ->
        let l = String.trim l in
        if String.length l > 6 && String.sub l 0 6 = "needs " then Some l else None) in
  Alcotest.(check (list string)) "HttpServer's module-level needs" [ "needs IO.NetListen" ] needs

(* ── listen_bad_cert_exits ─────────────────────────────────────────────── *)

let bad_cert_src = {|mod HttpsBadCert do
  needs IO.Process
  needs IO.NetListen
  needs IO.NetConnect.TLS

  fn env_int(name) do
    match Authority.must(Process.env(name)) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn main() needs IO.NetListen, IO.NetConnect.TLS, IO.Process do
    Authority.must(HttpServer.new(env_int("MARCH_TEST_HTTP_PORT"))
    |> HttpServer.tls(HttpServer.TlsFiles("/nonexistent/march-cert.pem", "/nonexistent/march-key.pem"))
    |> HttpServer.plug(fn c -> HttpServer.text(c, 200, "should never serve"))
    |> HttpServer.listen())
  end
end
|}

let test_listen_bad_cert_exits () =
  match compile_src ~slug:"badcert" bad_cert_src with
  | None -> ()
  | Some (_, bin) ->
    let port = Test_http_native.pick_free_port () in
    let st, out =
      run_capture ~env:[| Printf.sprintf "MARCH_TEST_HTTP_PORT=%d" port |] ~timeout:5. [| bin |] in
    (match st with
     | `Exited rc when rc <> 0 -> ()
     | st -> Alcotest.failf "server with a missing certificate %s (want a nonzero exit within 5 s):\n%s"
               (show_status st) out);
    if not (contains out "/nonexistent/march-cert.pem") then
      Alcotest.failf "the startup error does not name the missing file:\n%s" out;
    if not (port_refuses port) then
      Alcotest.failf "port %d accepts connections after a failed startup" port

(* ── Deadlines (plain HTTP) ──────────────────────────────────────────── *)

(* Every timeout is 2 s, so a connection the server should cut is cut well
   inside the test's windows, and one it must keep (a slow transfer that
   keeps moving) outlives several timeouts. *)
let deadline_server_src = {|mod HttpsDeadlines do
  needs IO.Process
  needs IO.NetListen

  fn env_int(name) do
    match Authority.must(Process.env(name)) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn router(conn) do
    match (HttpServer.method(conn), HttpServer.path_info(conn)) do
    (:get, Nil) -> conn |> HttpServer.text(200, "ok")
    (:get, Cons("big", Cons(n, Nil))) ->
      match string_to_int(n) do
      Some(k) -> conn |> HttpServer.text(200, string_repeat("x", k))
      None -> conn |> HttpServer.text(400, "bad size")
      end
    (:post, Cons("upload", Nil)) ->
      conn |> HttpServer.text(200, int_to_string(string_byte_length(HttpServer.req_body(conn))))
    _ -> conn |> HttpServer.text(404, "Not Found")
    end
  end

  fn main() needs IO.NetListen, IO.Process do
    Authority.must(HttpServer.new(env_int("MARCH_TEST_HTTP_PORT"))
    |> HttpServer.idle_timeout(2)
    |> HttpServer.header_timeout(2)
    |> HttpServer.progress_timeout(2)
    |> HttpServer.plug(router)
    |> HttpServer.listen())
  end
end
|}

(** Seconds until the peer closes [fd] (read returns 0 or the connection is
    reset), draining whatever it sends; [None] if still open at [timeout]. *)
let wait_closed fd ~timeout =
  let t0 = Unix.gettimeofday () in
  let buf = Bytes.create 65536 in
  let rec go () =
    let left = t0 +. timeout -. Unix.gettimeofday () in
    if left <= 0. then None
    else match Unix.select [ fd ] [] [] left with
      | [], _, _ -> None
      | _ ->
        (match Unix.read fd buf 0 65536 with
         | 0 -> Some (Unix.gettimeofday () -. t0)
         | _ -> go ()
         | exception Unix.Unix_error ((Unix.ECONNRESET | Unix.EPIPE), _, _) ->
           Some (Unix.gettimeofday () -. t0))
  in
  go ()

(** Write without bailing: [false] once the peer is gone. *)
let try_send fd s =
  match Unix.write_substring fd s 0 (String.length s) with
  | _ -> true
  | exception Unix.Unix_error _ -> false

let assert_alive (ctx : Test_http_native.server_ctx) label =
  match ctx.child_status () with
  | `Alive -> ()
  | st -> ctx.bail (Printf.sprintf "%s: server not alive afterwards (%s)" label
                      (ctx.describe_status st))

let close_quietly fd = try Unix.close fd with Unix.Unix_error _ -> ()

let expect_closed_within ctx label fd ~lo ~hi =
  match wait_closed fd ~timeout:(hi +. 2.) with
  | None -> ctx.Test_http_native.bail (Printf.sprintf "%s: connection still open after %.1fs" label (hi +. 2.))
  | Some t when t < lo || t > hi ->
    ctx.bail (Printf.sprintf "%s: closed after %.2fs, want %.1f-%.1fs" label t lo hi)
  | Some _ -> ()

let d_idle_closes (ctx : Test_http_native.server_ctx) =
  let fd = ctx.connect_or_bail "idle_closes" in
  expect_closed_within ctx "idle_closes" fd ~lo:1.5 ~hi:4.5;
  close_quietly fd

let d_idle_after_response (ctx : Test_http_native.server_ctx) =
  let fd = ctx.connect_or_bail "idle_after_response" in
  ctx.send fd (ctx.request_bytes ~meth:"GET" ~path:"/" ~body:"" ~keep_alive:true);
  let pending = ref "" in
  ctx.check_response "idle_after_response" ~exp_status:200 ~exp_body:"ok"
    (ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 10.));
  expect_closed_within ctx "idle_after_response" fd ~lo:1.0 ~hi:4.5;
  close_quietly fd

let d_slowloris_closes (ctx : Test_http_native.server_ctx) =
  let fd = ctx.connect_or_bail "slowloris" in
  let t0 = Unix.gettimeofday () in
  ignore (try_send fd "GET / HTTP/1.1\r\nX-Slow: ");
  let rec drip () =
    let el = Unix.gettimeofday () -. t0 in
    if el > 6.5 then ctx.bail "slowloris: still open 6.5s after the first byte although headers never completed"
    else match Unix.select [ fd ] [] [] 0.5 with
      | [], _, _ -> if try_send fd "a" then drip () else el
      | _ ->
        (match Unix.read fd (Bytes.create 4096) 0 4096 with
         | 0 -> Unix.gettimeofday () -. t0
         | _ -> drip ()
         | exception Unix.Unix_error _ -> Unix.gettimeofday () -. t0)
  in
  let t = drip () in
  if t > 4.5 then ctx.bail (Printf.sprintf "slowloris: closed only after %.2fs (want < 4.5s)" t);
  close_quietly fd

let upload_head n =
  Printf.sprintf "POST /upload HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\
                  Content-Length: %d\r\n\r\n" n

let d_slow_upload_survives (ctx : Test_http_native.server_ctx) =
  let fd = ctx.connect_or_bail "slow_upload" in
  ctx.send fd (upload_head 40000);
  for _ = 1 to 10 do
    Unix.sleepf 1.0;
    if not (try_send fd (String.make 4000 'u')) then
      ctx.bail "slow_upload: the server cut an upload that kept making progress"
  done;
  let pending = ref "" in
  ctx.check_response "slow_upload" ~exp_status:200 ~exp_body:"40000"
    (ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 10.));
  close_quietly fd

let d_stalled_upload_cut (ctx : Test_http_native.server_ctx) =
  let fd = ctx.connect_or_bail "stalled_upload" in
  ctx.send fd (upload_head 40000 ^ String.make 4000 'u');
  expect_closed_within ctx "stalled_upload" fd ~lo:1.0 ~hi:4.5;
  close_quietly fd

let big = 4 * 1024 * 1024

(* A small receive buffer keeps what the kernel can absorb on the client's
   side far below the response, so "the server stopped sending" shows. *)
let connect_small_rcvbuf (ctx : Test_http_native.server_ctx) =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt_int s Unix.SO_RCVBUF 16384;
  (try Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, ctx.port))
   with Unix.Unix_error (e, _, _) ->
     ctx.bail ("connect: " ^ Unix.error_message e));
  s

let d_slow_reader_survives (ctx : Test_http_native.server_ctx) =
  let fd = connect_small_rcvbuf ctx in
  ctx.send fd (Printf.sprintf "GET /big/%d HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" big);
  (* 256 KB every 0.3 s: about 5 s for 4 MiB, never 2 s without progress. *)
  let got = Buffer.create (big + 1024) in
  let chunk = Bytes.create 262144 in
  let t0 = Unix.gettimeofday () in
  let rec go () =
    if Unix.gettimeofday () -. t0 > 60. then ctx.bail "slow_reader: response not complete after 60s";
    Unix.sleepf 0.3;
    let rec fill want =
      if want > 0 then
        match Unix.select [ fd ] [] [] 0.0 with
        | [], _, _ -> ()
        | _ ->
          (match Unix.read fd chunk 0 want with
           | 0 -> raise Exit
           | n -> Buffer.add_subbytes got chunk 0 n; fill (want - n)
           | exception Unix.Unix_error _ -> raise Exit)
    in
    match fill 262144 with
    | () -> go ()
    | exception Exit -> ()
  in
  go ();
  let resp = Buffer.contents got in
  match Test_http_native.find_from resp "\r\n\r\n" 0 with
  | None -> ctx.bail "slow_reader: no response headers"
  | Some h ->
    let body_len = String.length resp - h - 4 in
    if body_len <> big then
      ctx.bail (Printf.sprintf "slow_reader: body %d bytes, want %d (cut mid-transfer?)" body_len big);
    String.iteri (fun i ch -> if i > h + 3 && ch <> 'x' then
                     ctx.bail (Printf.sprintf "slow_reader: corrupt byte at %d" i)) resp;
    close_quietly fd

let d_stalled_reader_cut (ctx : Test_http_native.server_ctx) =
  let fd = connect_small_rcvbuf ctx in
  ctx.send fd (Printf.sprintf "GET /big/%d HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" big);
  Unix.sleepf 6.0;
  (* Now drain fast: a server that cut the stalled transfer delivers EOF
     well before the 4 MiB body is complete. *)
  let total = ref 0 in
  let buf = Bytes.create 65536 in
  let t0 = Unix.gettimeofday () in
  let rec go () =
    if Unix.gettimeofday () -. t0 > 8. then
      ctx.bail (Printf.sprintf "stalled_reader: still open after 6s stall + 8s (%d bytes read)" !total)
    else match Unix.select [ fd ] [] [] 1.0 with
      | [], _, _ -> go ()
      | _ ->
        (match Unix.read fd buf 0 65536 with
         | 0 -> ()
         | n -> total := !total + n; go ()
         | exception Unix.Unix_error _ -> ())
  in
  go ();
  if !total >= big then
    ctx.bail (Printf.sprintf "stalled_reader: the whole body (%d bytes) arrived; the stalled transfer was not cut" !total);
  close_quietly fd

let deadline_cases =
  [ ("idle_closes", d_idle_closes);
    ("idle_after_response", d_idle_after_response);
    ("slowloris_closes", d_slowloris_closes);
    ("slow_upload_survives", d_slow_upload_survives);
    ("stalled_upload_cut", d_stalled_upload_cut);
    ("slow_reader_survives", d_slow_reader_survives);
    ("stalled_reader_cut", d_stalled_reader_cut) ]

(** The three server modes: the event loop (default), the thread pool, and
    the pool's sequential variant, which serves on the accept loop's green
    thread. Every runtime-behaviour group below runs over all three. *)
let modes =
  [ ("evloop", true, [||]);
    ("pool", false, [||]);
    ("sequential", false, [| "MARCH_HTTP_SEQUENTIAL=1" |]) ]

(* One compiled server per mode; every case runs against it in turn and
   checks it is still alive. *)
let run_deadlines ~mode ~evloop ~extra_env () =
  Test_http_native.with_compiled_server ~extra_env ~variant:("deadlines, " ^ mode)
    ~slug:("deadlines" ^ mode) ~evloop ~server_src:deadline_server_src (fun ctx ->
      List.iter (fun (name, f) -> f ctx; assert_alive ctx name) deadline_cases)

(* ── TLS client and certificates (openssl CLI) ────────────────────────── *)

type pki = { dir : string; ca : string; cert : string; key : string }

let sh cmd =
  if Sys.command cmd <> 0 then Alcotest.failf "command failed: %s" cmd

let write_text path text =
  let oc = open_out_bin path in
  output_string oc text;
  close_out oc

let () = Random.self_init ()

(** A throwaway P-256 CA and a leaf for localhost / 127.0.0.1 signed by it,
    as PEM files in [dir] prefixed by [name]. [days] < 0 makes a leaf that
    expired yesterday. *)
let make_pki ~dir ~name ?(days = 2) () =
  let p f = Filename.concat dir (name ^ "-" ^ f) in
  let q = Filename.quote in
  let ca_key = p "ca.key" and ca = p "ca.pem" and key = p "key.pem"
  and csr = p "leaf.csr" and cert = p "cert.pem" and ext = p "ext.cnf" in
  write_text ext "subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\n";
  sh (Printf.sprintf "openssl ecparam -name prime256v1 -genkey -noout -out %s 2>/dev/null" (q ca_key));
  sh (Printf.sprintf "openssl req -x509 -new -key %s -subj /CN=march-test-ca-%s -days 3 -out %s 2>/dev/null"
        (q ca_key) name (q ca));
  sh (Printf.sprintf "openssl ecparam -name prime256v1 -genkey -noout -out %s 2>/dev/null" (q key));
  sh (Printf.sprintf "openssl req -new -key %s -subj /CN=localhost -out %s 2>/dev/null" (q key) (q csr));
  let sign validity =
    Sys.command (Printf.sprintf
      "openssl x509 -req -in %s -CA %s -CAkey %s -set_serial %d %s -extfile %s -out %s 2>/dev/null"
      (q csr) (q ca) (q ca_key) (1000 + Random.int 1_000_000) validity (q ext) (q cert)) = 0
    && (try (Unix.stat cert).Unix.st_size > 0 with Unix.Unix_error _ -> false) in
  if days >= 0 then begin
    if not (sign (Printf.sprintf "-days %d" days)) then Alcotest.fail "openssl x509 -req failed"
  end else begin
    (* An already-expired leaf: -not_after where the CLI has it (OpenSSL >=
       3.4), else a negative -days (older releases accept it). *)
    let stamp ago =
      let t = Unix.gmtime (Unix.time () -. ago) in
      Printf.sprintf "%04d%02d%02d%02d%02d%02dZ" (t.tm_year + 1900) (t.tm_mon + 1)
        t.tm_mday t.tm_hour t.tm_min t.tm_sec in
    if not (sign (Printf.sprintf "-not_before %s -not_after %s" (stamp 172800.) (stamp 86400.)))
       && not (sign "-days -1") then
      Alcotest.fail "cannot make an expired certificate with this openssl CLI"
  end;
  { dir; ca; cert; key }

(* s_client children, by the socket end handed to the test, so a close (or
   the end of a run) can reap them. *)
let s_clients : (Unix.file_descr, int) Hashtbl.t = Hashtbl.create 16

let tls_close fd =
  (try Unix.close fd with Unix.Unix_error _ -> ());
  match Hashtbl.find_opt s_clients fd with
  | None -> ()
  | Some pid ->
    Hashtbl.remove s_clients fd;
    (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
    (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ())

let reap_s_clients () =
  Hashtbl.fold (fun fd _ acc -> fd :: acc) s_clients [] |> List.iter tls_close

(** A TLS connection to the server through [openssl s_client -quiet]: the
    returned socket carries plaintext both ways, so the plain-HTTP helpers
    ([send], [read_response]) work on it unchanged. The certificate is
    verified against [ca]; [sni] = None sends no server name. *)
let tls_connect_or_bail (ctx : Test_http_native.server_ctx) ?port ~ca ?(sni = Some "localhost") ?alpn () =
  let port = match port with Some p -> p | None -> ctx.port in
  let parent, child = Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  let argv = Array.of_list
      ([ "openssl"; "s_client"; "-quiet"; "-connect"; Printf.sprintf "127.0.0.1:%d" port;
         "-CAfile"; ca; "-verify_return_error" ]
       @ (match sni with Some n -> [ "-servername"; n ] | None -> [ "-noservername" ])
       @ (match alpn with Some a -> [ "-alpn"; a ] | None -> [])) in
  let devnull = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
  let pid =
    try Unix.create_process "openssl" argv child child devnull
    with Unix.Unix_error (e, _, _) ->
      ctx.bail ("cannot run openssl s_client: " ^ Unix.error_message e) in
  Unix.close child;
  Unix.close devnull;
  Hashtbl.replace s_clients parent pid;
  parent

(* ── A small HTTP/2 client over any descriptor ──────────────────────────── *)
(* Enough to watch one connection frame by frame, which curl cannot show:
   the GOAWAY, what happens to each stream, and how the connection ends.
   Request header blocks are HPACK literals, so no encoder is needed; a
   response's status is read from its first byte (0x88 is ":status: 200"). *)
module H2c = struct
  type frame = { ty : int; flags : int; sid : int; body : string }
  type t = { fd : Unix.file_descr; buf : Buffer.t; mutable frames : frame list (* newest first *);
             mutable ended : string option (* "eof", or the read's error *);
             mutable credit : bool (* answer DATA with WINDOW_UPDATEs *) }

  let be n bytes = String.init bytes (fun i -> Char.chr ((n lsr (8 * (bytes - 1 - i))) land 0xff))
  let rd s off n =
    let r = ref 0 in
    for i = off to off + n - 1 do r := (!r lsl 8) lor Char.code s.[i] done; !r
  let frame ty flags sid body = be (String.length body) 3 ^ be ty 1 ^ be flags 1 ^ be sid 4 ^ body
  let send t str =
    try ignore (Unix.write_substring t.fd str 0 (String.length str)) with Unix.Unix_error _ -> ()
  let connect fd =
    let t = { fd; buf = Buffer.create 4096; frames = []; ended = None; credit = true } in
    send t ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" ^ frame 4 0 0 "");
    t
  let get t sid path =
    let lit n v = "\000" ^ be (String.length n) 1 ^ n ^ be (String.length v) 1 ^ v in
    send t (frame 1 5 sid (lit ":method" "GET" ^ lit ":scheme" "http" ^ lit ":path" path
                           ^ lit ":authority" "t"))
  let ping t = send t (frame 6 0 0 "h2-probe")

  let rec parse t =
    let b = Buffer.contents t.buf in
    let len = if String.length b >= 9 then rd b 0 3 else max_int in
    if len < max_int && String.length b >= 9 + len then begin
      let f = { ty = rd b 3 1; flags = rd b 4 1; sid = rd b 5 4 land 0x7fffffff; body = String.sub b 9 len } in
      t.frames <- f :: t.frames;
      Buffer.clear t.buf;
      Buffer.add_string t.buf (String.sub b (9 + len) (String.length b - 9 - len));
      if f.ty = 0 && len > 0 && t.credit then
        send t (frame 8 0 0 (be len 4) ^ (if f.flags land 1 = 0 then frame 8 0 f.sid (be len 4) else ""));
      parse t
    end

  (* Read until [until t] holds, the connection ends, or [within] seconds. *)
  let wait t ~within until =
    let deadline = Unix.gettimeofday () +. within and chunk = Bytes.create 65536 in
    let rec go () =
      let left = deadline -. Unix.gettimeofday () in
      if until t then true
      else if t.ended <> None || left <= 0. then false
      else begin
        (match Unix.select [ t.fd ] [] [] left with
         | [], _, _ -> ()
         | _ ->
           (match Unix.read t.fd chunk 0 (Bytes.length chunk) with
            | 0 -> t.ended <- Some "eof"
            | n -> Buffer.add_subbytes t.buf chunk 0 n; parse t
            | exception Unix.Unix_error (e, _, _) -> t.ended <- Some (Unix.error_message e)));
        go ()
      end in
    go ()

  let of_stream t sid ty = List.filter (fun f -> f.sid = sid && f.ty = ty) (List.rev t.frames)
  let body t sid = String.concat "" (List.map (fun f -> f.body) (of_stream t sid 0))
  let finished t sid = List.exists (fun f -> f.sid = sid && f.ty <= 1 && f.flags land 1 = 1) t.frames
  let ok t sid = match of_stream t sid 1 with
    | f :: _ -> f.body <> "" && f.body.[0] = '\x88' | [] -> false
  (* The last stream id of the server's GOAWAY. *)
  let goaway t = match of_stream t 0 7 with
    | f :: _ -> Some (rd f.body 0 4 land 0x7fffffff, rd f.body 4 4) | [] -> None
  let refused t sid = List.exists (fun f -> f.body = be 7 4) (of_stream t sid 3)
  let show t =
    String.concat " " (List.rev_map (fun f ->
        Printf.sprintf "%d/%d/%d:%d" f.ty f.flags f.sid (String.length f.body)) t.frames)
    ^ (match t.ended with Some e -> " [" ^ e ^ "]" | None -> " [open]")
end

let connect_port (ctx : Test_http_native.server_ctx) port =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  (try Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, port))
   with Unix.Unix_error (e, _, _) ->
     ctx.bail (Printf.sprintf "connect 127.0.0.1:%d: %s" port (Unix.error_message e)));
  s

(* ── HTTPS (event loop, then the other modes) ───────────────────────────── *)

let https_server_src = {|mod HttpsE2e do
  needs IO.Process
  needs IO.NetListen
  needs IO.WebSocket
  needs IO.Spawn

  fn env_str(name) do
    match Authority.must(Process.env(name)) do
    Some(s) -> s
    None -> ""
    end
  end

  fn env_int(name) do
    match string_to_int(env_str(name)) do
    Some(n) -> n
    None -> 0
    end
  end

  fn sum_bytes(s, i, n, acc) do
    if i >= n do acc
    else sum_bytes(s, i + 1, n, (acc + string_byte_at(s, i)) % 1000003)
    end
  end

  fn ws_echo_loop(socket) do
    match WebSocket.recv(socket) do
    TextFrame(msg) ->
      WebSocket.send_frame(socket, TextFrame(msg))
      ws_echo_loop(socket)
    Close(_, _) -> ()
    _ -> ws_echo_loop(socket)
    end
  end

  fn push_loop(socket, i) do
    if i > 200 do ()
    else
      WebSocket.send_frame(socket, TextFrame("push " ++ int_to_string(i)))
      push_loop(socket, i + 1)
    end
  end

  -- Another task pushes 200 frames while this handler sits in recv: two
  -- threads on one connection at once.
  fn ws_push(socket) do
    let _t = Task.async(fn () -> push_loop(socket, 1))
    ws_echo_loop(socket)
  end

  -- A task that keeps sending after its handler returned (the connection
  -- is closed and its fd may be reused by then).
  fn late_loop(socket, i) do
    if i > 100 do ()
    else
      sleep_ms(20)
      WebSocket.send_frame(socket, TextFrame("late " ++ int_to_string(i)))
      late_loop(socket, i + 1)
    end
  end

  fn ws_late(socket) do
    let _t = Task.async(fn () -> late_loop(socket, 1))
    match WebSocket.recv(socket) do
    _ -> ()
    end
  end

  fn big_push(socket, tag, i) do
    if i > 200 do ()
    else
      WebSocket.send_frame(socket, TextFrame(tag ++ " " ++ int_to_string(i) ++ " " ++ string_repeat("p", 4000)))
      big_push(socket, tag, i + 1)
    end
  end

  -- Two tasks push 200 large frames each to a client that is not reading.
  fn ws_push2(socket) do
    let _a = Task.async(fn () -> big_push(socket, "A", 1))
    let _b = Task.async(fn () -> big_push(socket, "B", 1))
    ws_echo_loop(socket)
  end

  fn router(conn) do
    match (HttpServer.method(conn), HttpServer.path_info(conn)) do
    (:get, Cons("ws", Nil)) -> WebSocket.upgrade(conn, fn s -> ws_echo_loop(s))
    (:get, Cons("wspush", Nil)) -> WebSocket.upgrade(conn, fn s -> ws_push(s))
    (:get, Cons("wslate", Nil)) -> WebSocket.upgrade(conn, fn s -> ws_late(s))
    (:get, Cons("wspush2", Nil)) -> WebSocket.upgrade(conn, fn s -> ws_push2(s))
    (:get, Cons("echo", Nil)) -> conn |> HttpServer.text(200, "echo:" ++ HttpServer.query_string(conn))
    (:head, Cons("echo", Nil)) -> conn |> HttpServer.text(200, "")
    (:get, Cons("hints", Nil)) ->
      conn
      |> HttpServer.send_early_hints([Header("Link", "</style.css>; rel=preload; as=style")])
      |> HttpServer.text(200, "hinted")
    (:get, Cons("scheme", Nil)) -> conn |> HttpServer.text(200, HttpServer.scheme(conn))
    (:get, Cons("big", Cons(n, Nil))) ->
      match string_to_int(n) do
      Some(k) -> conn |> HttpServer.text(200, string_repeat("x", k))
      None -> conn |> HttpServer.text(400, "bad size")
      end
    (:post, Cons("upload", Nil)) ->
      let b = HttpServer.req_body(conn)
      let n = string_byte_length(b)
      conn |> HttpServer.text(200, int_to_string(n) ++ ":" ++ int_to_string(sum_bytes(b, 0, n, 0)))
    _ -> conn |> HttpServer.text(404, "Not Found")
    end
  end

  fn plain(conn) do
    match HttpServer.path_info(conn) do
    Cons("ws", Nil) -> WebSocket.upgrade(conn, fn s -> ws_echo_loop(s))
    Cons("scheme", Nil) -> conn |> HttpServer.text(200, "plain:" ++ HttpServer.scheme(conn))
    _ -> conn |> HttpServer.text(200, "plain-pipeline")
    end
  end

  fn main() needs IO.NetListen, IO.Process, IO.WebSocket, IO.Spawn do
    Authority.must(HttpServer.new(env_int("MARCH_TEST_HTTP_PORT"))
    |> HttpServer.tls(HttpServer.TlsFiles(env_str("MARCH_TEST_CERT"), env_str("MARCH_TEST_KEY")))
    |> HttpServer.tls_handshake_timeout(2)
    |> HttpServer.idle_timeout(2)
    |> HttpServer.plain_listener(env_int("MARCH_TEST_PLAIN_PORT"), [plain])
    |> HttpServer.plug(router)
    |> HttpServer.listen())
  end
end
|}

type https_env = { ctx : Test_http_native.server_ctx; pki : pki; plain_port : int }

let get_req path = Printf.sprintf "GET %s HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n" path

let one_shot (h : https_env) fd label path ~status ~body =
  h.ctx.send fd (h.ctx.request_bytes ~meth:"GET" ~path ~body:"" ~keep_alive:false);
  let pending = ref "" in
  h.ctx.check_response label ~exp_status:status ~exp_body:body
    (h.ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 20.))

let h_basic (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  one_shot h fd "https_basic" "/echo?x=1" ~status:200 ~body:"echo:x=1";
  tls_close fd

let h_early_hints (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  Fun.protect ~finally:(fun () -> tls_close fd) (fun () ->
    let head_req = h.ctx.request_bytes ~meth:"HEAD" ~path:"/echo" ~body:"" ~keep_alive:true in
    h.ctx.send fd (get_req "/echo?before" ^ head_req ^ get_req "/hints");
    let pending = ref "" in
    let read ?(head_only = false) () =
      h.ctx.read_response ~head_only fd pending ~deadline:(Unix.gettimeofday () +. 10.) in
    h.ctx.check_response "earlier HTTPS response" ~exp_status:200 ~exp_body:"echo:before" (read ());
    Test_http_native.check_head_response h.ctx "HTTPS HEAD before hint"
      ~status:200 ~length:None (read ~head_only:true ());
    let status, body, head = read () in
    h.ctx.check_response "HTTPS hint" ~exp_status:103 ~exp_body:"" (status, body, head);
    Alcotest.(check string) "HTTPS hint headers"
      "http/1.1 103 early hints\r\nlink: </style.css>; rel=preload; as=style" head;
    h.ctx.check_response "final HTTPS response" ~exp_status:200 ~exp_body:"hinted" (read ()))

let h_keepalive_65 (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  let pending = ref "" in
  for i = 1 to 65 do
    h.ctx.send fd (get_req (Printf.sprintf "/echo?i=%d" i));
    h.ctx.check_response (Printf.sprintf "https_keepalive %d/65" i) ~exp_status:200
      ~exp_body:(Printf.sprintf "echo:i=%d" i)
      (h.ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 20.))
  done;
  tls_close fd

let h_pipelined (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  h.ctx.send fd (String.concat "" (List.init 16 (fun i -> get_req (Printf.sprintf "/echo?p=%d" i))));
  let pending = ref "" in
  for i = 0 to 15 do
    h.ctx.check_response (Printf.sprintf "https_pipelined %d/16" i) ~exp_status:200
      ~exp_body:(Printf.sprintf "echo:p=%d" i)
      (h.ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 20.))
  done;
  tls_close fd

let h_post_large (h : https_env) =
  let n = 200_000 in
  let payload = String.init n (fun i -> Char.chr (33 + (i * 7 mod 90))) in
  let sum = ref 0 in
  String.iter (fun c -> sum := (!sum + Char.code c) mod 1000003) payload;
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  h.ctx.send fd (h.ctx.request_bytes ~meth:"POST" ~path:"/upload" ~body:payload ~keep_alive:false);
  let pending = ref "" in
  h.ctx.check_response "https_post_large" ~exp_status:200
    ~exp_body:(Printf.sprintf "%d:%d" n !sum)
    (h.ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 30.));
  tls_close fd

let h_scheme (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  one_shot h fd "https_scheme over TLS" "/scheme" ~status:200 ~body:"https";
  tls_close fd;
  let pfd = connect_port h.ctx h.plain_port in
  one_shot h pfd "https_scheme on the plain port" "/scheme" ~status:200 ~body:"plain:http";
  close_quietly pfd

let h_no_sni (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca ~sni:None () in
  one_shot h fd "https_no_sni" "/echo?x=nosni" ~status:200 ~body:"echo:x=nosni";
  tls_close fd

let h_plaintext_to_tls_port (h : https_env) =
  let fd = h.ctx.connect_or_bail "plaintext to the TLS port" in
  ignore (try_send fd "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
  (match wait_closed fd ~timeout:2.0 with
   | Some _ -> ()
   | None -> h.ctx.bail "https_plaintext_to_tls_port: plain HTTP on the TLS port was not closed within 2s");
  close_quietly fd;
  assert_alive h.ctx "https_plaintext_to_tls_port";
  h_basic h

let h_slow_reader_big (h : https_env) =
  let size = 1048576 in
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  h.ctx.send fd (String.concat "" (List.init 4 (fun _ -> get_req (Printf.sprintf "/big/%d" size))));
  (* Read 32 KB every 50 ms into one buffer, then frame the 4 responses. *)
  let got = Buffer.create (4 * size + 4096) in
  let chunk = Bytes.create 32768 in
  let t0 = Unix.gettimeofday () in
  let have_all () =
    let s = Buffer.contents got in
    let rec count from k =
      if k = 4 then true
      else match Test_http_native.find_from s "\r\n\r\n" from with
        | None -> false
        | Some h -> h + 4 + size <= String.length s && count (h + 4 + size) (k + 1) in
    count 0 0 in
  while not (have_all ()) do
    if Unix.gettimeofday () -. t0 > 90. then
      h.ctx.bail (Printf.sprintf "https_slow_reader_big: only %d bytes after 90s" (Buffer.length got));
    Unix.sleepf 0.05;
    match Unix.select [ fd ] [] [] 1.0 with
    | [], _, _ -> ()
    | _ ->
      (match Unix.read fd chunk 0 32768 with
       | 0 -> h.ctx.bail (Printf.sprintf "https_slow_reader_big: closed after %d bytes" (Buffer.length got))
       | n -> Buffer.add_subbytes got chunk 0 n)
  done;
  let pending = ref (Buffer.contents got) in
  for i = 1 to 4 do
    let (st, body, _) = h.ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 5.) in
    if st <> 200 || String.length body <> size || String.exists (fun c -> c <> 'x') body then
      h.ctx.bail (Printf.sprintf "https_slow_reader_big: response %d/4 wrong (status %d, %d bytes)"
                    i st (String.length body))
  done;
  tls_close fd

let h_fd_reuse (h : https_env) =
  for i = 1 to 50 do
    let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
    one_shot h fd (Printf.sprintf "fd_reuse TLS %d/50" i) "/echo?r=1" ~status:200 ~body:"echo:r=1";
    tls_close fd
  done;
  for i = 1 to 50 do
    let fd = connect_port h.ctx h.plain_port in
    one_shot h fd (Printf.sprintf "fd_reuse plain %d/50" i) "/scheme" ~status:200 ~body:"plain:http";
    close_quietly fd
  done

let h_handshake_timeout (h : https_env) =
  let fd = h.ctx.connect_or_bail "handshake timeout" in
  expect_closed_within h.ctx "handshake_timeout" fd ~lo:1.5 ~hi:4.5;
  close_quietly fd

let h_plain_own_pipeline (h : https_env) =
  let fd = connect_port h.ctx h.plain_port in
  one_shot h fd "plain_listener_own_pipeline" "/echo?x=1" ~status:200 ~body:"plain-pipeline";
  close_quietly fd

(* ── A minimal WebSocket client (RFC 6455) over any byte stream ─────────── *)

let ws_key = "dGhlIHNhbXBsZSBub25jZQ=="
let ws_accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="     (* RFC 6455 section 1.3 example *)

(* Read until [pending] holds at least [n] bytes. *)
let rec ws_fill (ctx : Test_http_native.server_ctx) fd pending n ~deadline =
  if String.length !pending < n then begin
    let left = deadline -. Unix.gettimeofday () in
    if left <= 0. then ctx.bail (Printf.sprintf "websocket: timed out waiting for %d bytes" n);
    (match Unix.select [ fd ] [] [] left with
     | [], _, _ -> ()
     | _ ->
       let b = Bytes.create 65536 in
       (match Unix.read fd b 0 65536 with
        | 0 -> ctx.bail "websocket: connection closed"
        | k -> pending := !pending ^ Bytes.sub_string b 0 k
        | exception Unix.Unix_error (e, _, _) -> ctx.bail ("websocket read: " ^ Unix.error_message e)));
    ws_fill ctx fd pending n ~deadline
  end

let ws_upgrade (ctx : Test_http_native.server_ctx) fd path =
  ctx.send fd (Printf.sprintf
    "GET %s HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
     Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" path ws_key);
  let pending = ref "" in
  let deadline = Unix.gettimeofday () +. 20. in
  let rec head () =
    match Test_http_native.find_from !pending "\r\n\r\n" 0 with
    | Some i -> i
    | None -> ws_fill ctx fd pending (String.length !pending + 1) ~deadline; head () in
  let h = head () in
  let hdr = String.sub !pending 0 h in
  if not (contains hdr "101") || not (contains hdr ws_accept) then
    ctx.bail (Printf.sprintf "websocket upgrade of %s: bad response %S" path hdr);
  pending := String.sub !pending (h + 4) (String.length !pending - h - 4);
  pending

let ws_send_text (ctx : Test_http_native.server_ctx) fd msg =
  let n = String.length msg in
  let b = Buffer.create (n + 14) in
  Buffer.add_char b '\x81';
  if n < 126 then Buffer.add_char b (Char.chr (0x80 lor n))
  else if n < 65536 then begin
    Buffer.add_char b (Char.chr (0x80 lor 126));
    Buffer.add_char b (Char.chr (n lsr 8)); Buffer.add_char b (Char.chr (n land 0xff))
  end else begin
    Buffer.add_char b (Char.chr (0x80 lor 127));
    for i = 7 downto 0 do Buffer.add_char b (Char.chr ((n lsr (8 * i)) land 0xff)) done
  end;
  let mask = "\x12\x34\x56\x78" in
  Buffer.add_string b mask;
  String.iteri (fun i c -> Buffer.add_char b (Char.chr (Char.code c lxor Char.code mask.[i land 3]))) msg;
  ctx.send fd (Buffer.contents b)

(* One unmasked server frame: (opcode, payload). *)
let ws_read_frame (ctx : Test_http_native.server_ctx) fd pending ~deadline =
  ws_fill ctx fd pending 2 ~deadline;
  let b0 = Char.code !pending.[0] and b1 = Char.code !pending.[1] in
  let len7 = b1 land 0x7f in
  let hl, len =
    if len7 < 126 then 2, len7
    else if len7 = 126 then begin
      ws_fill ctx fd pending 4 ~deadline;
      4, (Char.code !pending.[2] lsl 8) lor Char.code !pending.[3]
    end else begin
      ws_fill ctx fd pending 10 ~deadline;
      let v = ref 0 in
      for i = 2 to 9 do v := (!v lsl 8) lor Char.code !pending.[i] done;
      10, !v
    end in
  ws_fill ctx fd pending (hl + len) ~deadline;
  let payload = String.sub !pending hl len in
  pending := String.sub !pending (hl + len) (String.length !pending - hl - len);
  (b0 land 0x0f, payload)

let ws_expect_text ctx fd pending label want =
  match ws_read_frame ctx fd pending ~deadline:(Unix.gettimeofday () +. 20.) with
  | (1, got) when got = want -> ()
  | (op, got) ->
    ctx.Test_http_native.bail (Printf.sprintf "%s: want text %S, got opcode %d (%d bytes) %S" label
                                 (if String.length want > 60 then String.sub want 0 60 ^ "..." else want)
                                 op (String.length got)
                                 (if String.length got > 60 then String.sub got 0 60 ^ "..." else got))

let w_echo (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  let pending = ws_upgrade h.ctx fd "/ws" in
  for i = 1 to 20 do
    let m = Printf.sprintf "msg %d" i in
    ws_send_text h.ctx fd m;
    ws_expect_text h.ctx fd pending (Printf.sprintf "wss_echo %d/20" i) m
  done;
  tls_close fd

let w_large_frame (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  let pending = ws_upgrade h.ctx fd "/ws" in
  let m = String.init 100_000 (fun i -> Char.chr (97 + (i mod 26))) in
  ws_send_text h.ctx fd m;
  ws_expect_text h.ctx fd pending "wss_large_frame" m;
  tls_close fd

let w_idle (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  let pending = ws_upgrade h.ctx fd "/ws" in
  Unix.sleepf 6.0;                         (* idle_timeout is 2 s *)
  ws_send_text h.ctx fd "still here";
  ws_expect_text h.ctx fd pending "wss_idle_outlives_idle_timeout" "still here";
  tls_close fd

let w_concurrent_push (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  let pending = ws_upgrade h.ctx fd "/wspush" in
  let deadline = Unix.gettimeofday () +. 5. in
  for i = 1 to 200 do
    match ws_read_frame h.ctx fd pending ~deadline with
    | (1, got) when got = Printf.sprintf "push %d" i -> ()
    | (op, got) -> h.ctx.bail (Printf.sprintf "wss_concurrent_push: frame %d: opcode %d %S" i op got)
  done;
  tls_close fd

let w_plain_unchanged (h : https_env) =
  let fd = connect_port h.ctx h.plain_port in
  let pending = ws_upgrade h.ctx fd "/ws" in
  for i = 1 to 5 do
    let m = Printf.sprintf "plain %d" i in
    ws_send_text h.ctx fd m;
    ws_expect_text h.ctx fd pending (Printf.sprintf "ws_plain_unchanged %d/5" i) m
  done;
  close_quietly fd

(* C1: a task sends after its handler returned while new TLS connections
   take the freed fd numbers; every new connection must be served intact. *)
let w_send_after_close (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  let _pending = ws_upgrade h.ctx fd "/wslate" in
  ws_send_text h.ctx fd "go";               (* the handler returns on it *)
  Unix.sleepf 0.1;
  tls_close fd;
  for i = 1 to 40 do
    let c = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
    one_shot h c (Printf.sprintf "send_after_close churn %d/40" i) "/echo?c=1" ~status:200 ~body:"echo:c=1";
    tls_close c
  done;
  Unix.sleepf 2.5                           (* the late sender runs out *)

(* I1: two pushers, a client that reads nothing for 2 s. All 400 frames
   arrive, each pusher's in order. With one scheduler thread a sender that
   parks holding a lock deadlocks the other. *)
let w_two_pushers (h : https_env) =
  let fd = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  let pending = ws_upgrade h.ctx fd "/wspush2" in
  Unix.sleepf 2.0;
  let next = Hashtbl.create 2 in
  Hashtbl.replace next "A" 1; Hashtbl.replace next "B" 1;
  let deadline = Unix.gettimeofday () +. 30. in
  for _ = 1 to 400 do
    match ws_read_frame h.ctx fd pending ~deadline with
    | (1, got) ->
      (match String.split_on_char ' ' got with
       | tag :: n :: _ when Hashtbl.mem next tag ->
         let want = Hashtbl.find next tag in
         if int_of_string_opt n <> Some want then
           h.ctx.bail (Printf.sprintf "two_pushers: %s frame %s, want %d" tag n want);
         Hashtbl.replace next tag (want + 1)
       | _ -> h.ctx.bail (Printf.sprintf "two_pushers: unexpected frame %S"
                            (String.sub got 0 (min 40 (String.length got)))))
    | (op, _) -> h.ctx.bail (Printf.sprintf "two_pushers: opcode %d" op)
  done;
  tls_close fd

(* I2: a client stalled behind a 16 MiB response (more than every buffer between that ends in an upgrade
   must not stall others on its loop thread (the event loop runs one thread
   here); once it reads, its WebSocket works. *)
let w_upgrade_behind_slow_reader (h : https_env) =
  let x = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  h.ctx.send x (get_req "/big/16777216"
                ^ Printf.sprintf "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n\
                                  Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\n\
                                  Sec-WebSocket-Version: 13\r\n\r\n" ws_key);
  Unix.sleepf 0.5;
  let t0 = Unix.gettimeofday () in
  let y = tls_connect_or_bail h.ctx ~ca:h.pki.ca () in
  one_shot h y "upgrade_behind_slow_reader: another client" "/echo?y=1" ~status:200 ~body:"echo:y=1";
  tls_close y;
  let took = Unix.gettimeofday () -. t0 in
  if took > 5. then
    h.ctx.bail (Printf.sprintf "upgrade_behind_slow_reader: another client waited %.1fs" took);
  let pending = ref "" in
  let (st, body, _) = h.ctx.read_response x pending ~deadline:(Unix.gettimeofday () +. 20.) in
  if st <> 200 || String.length body <> 16777216 then
    h.ctx.bail (Printf.sprintf "upgrade_behind_slow_reader: /big gave %d, %d bytes" st (String.length body));
  let deadline = Unix.gettimeofday () +. 20. in
  let rec head () =
    match Test_http_native.find_from !pending "\r\n\r\n" 0 with
    | Some i -> i
    | None -> ws_fill h.ctx x pending (String.length !pending + 1) ~deadline; head () in
  let i = head () in
  if not (contains (String.sub !pending 0 i) ws_accept) then
    h.ctx.bail "upgrade_behind_slow_reader: no 101 after the response";
  pending := String.sub !pending (i + 4) (String.length !pending - i - 4);
  ws_send_text h.ctx x "after";
  ws_expect_text h.ctx x pending "upgrade_behind_slow_reader echo" "after";
  tls_close x

let ws_lifetime_cases =
  [ ("wss_send_after_close", w_send_after_close);
    ("wss_two_pushers", w_two_pushers);
    ("wss_upgrade_behind_slow_reader", w_upgrade_behind_slow_reader) ]

let https_cases =
  [ ("https_basic", h_basic);
    ("https_early_hints", h_early_hints);
    ("https_keepalive_65", h_keepalive_65);
    ("https_pipelined", h_pipelined);
    ("https_post_large", h_post_large);
    ("https_scheme", h_scheme);
    ("https_no_sni", h_no_sni);
    ("https_plaintext_to_tls_port", h_plaintext_to_tls_port);
    ("https_slow_reader_big", h_slow_reader_big);
    ("fd_reuse_plain_after_tls", h_fd_reuse);
    ("handshake_timeout", h_handshake_timeout);
    ("plain_listener_own_pipeline", h_plain_own_pipeline);
    ("wss_echo", w_echo);
    ("wss_large_frame", w_large_frame);
    ("wss_idle_outlives_idle_timeout", w_idle);
    ("wss_concurrent_push", w_concurrent_push);
    ("ws_plain_unchanged", w_plain_unchanged) ]

let run_https_cases ~cases ~tag ~mode ~evloop ~extra_env () =
  let dir = fresh_dir ("pki" ^ mode) in
  let pki = make_pki ~dir ~name:"a" () in
  let plain_port = Test_http_native.pick_free_port () in
  let extra_env = Array.append extra_env
      [| "MARCH_TEST_CERT=" ^ pki.cert; "MARCH_TEST_KEY=" ^ pki.key;
         Printf.sprintf "MARCH_TEST_PLAIN_PORT=%d" plain_port |] in
  Fun.protect ~finally:reap_s_clients (fun () ->
    Test_http_native.with_compiled_server ~extra_env ~variant:(tag ^ ", " ^ mode)
      ~slug:(tag ^ mode) ~evloop ~server_src:https_server_src (fun ctx ->
        let h = { ctx; pki; plain_port } in
        List.iter (fun (name, f) -> f h; assert_alive ctx name) cases))

let run_https = run_https_cases ~cases:https_cases ~tag:"https"

(* Two scheduler threads (main's green thread holds one: pthread_join on the
   event loop, select in the pool, so tasks get exactly one) and one loop
   thread: what a lock held across a park, or a loop thread waiting on one
   client, turns into a hang. *)
let run_ws_lifetime ~mode ~evloop ~extra_env () =
  run_https_cases ~cases:ws_lifetime_cases ~tag:"wsl" ~mode ~evloop
    ~extra_env:(Array.append extra_env [| "MARCH_NUM_SCHEDULERS=2"; "MARCH_HTTP_EVLOOP_THREADS=1" |]) ()

(* ── Rotation, reload_tls, bootstrap, expired startup ─────────────────── *)

let cert_serial path =
  let ic = Unix.open_process_in (Printf.sprintf "openssl x509 -in %s -noout -serial 2>/dev/null"
                                   (Filename.quote path)) in
  let l = try input_line ic with End_of_file -> "" in
  ignore (Unix.close_process_in ic);
  String.trim l

(** The serial of the leaf a NEW connection to [port] is served (no
    verification, so an expired leaf still reports). *)
let served_leaf_serial ~port ~ca =
  let ic = Unix.open_process_in (Printf.sprintf
      "openssl s_client -connect 127.0.0.1:%d -servername localhost -CAfile %s </dev/null 2>/dev/null \
       | openssl x509 -noout -serial 2>/dev/null" port (Filename.quote ca)) in
  let l = try input_line ic with End_of_file -> "" in
  ignore (Unix.close_process_in ic);
  String.trim l

(* Replace a file in one step, as certbot's symlink swap does. *)
let atomic_copy ~src ~dst =
  let tmp = dst ^ ".tmp" in
  write_text tmp (read_file_contents src);
  Unix.rename tmp dst

let count_sub hay needle =
  let n = String.length needle in
  let rec go i acc =
    match Test_http_native.find_from hay needle i with
    | None -> acc
    | Some j -> go (j + n) (acc + 1) in
  if n = 0 then 0 else go 0 0

let rotate_server_src = {|mod HttpsRotate do
  needs IO.Process
  needs IO.NetListen
  needs IO.NetConnect.TLS
  needs IO.FileRead
  needs IO.Spawn

  fn env_str(name) do
    match Authority.must(Process.env(name)) do
    Some(s) -> s
    None -> ""
    end
  end

  fn env_int(name) do
    match string_to_int(env_str(name)) do
    Some(n) -> n
    None -> 0
    end
  end

  fn read_or_empty(path) do
    match Authority.must(File.read(path)) do
    Ok(s) -> s
    Err(_) -> ""
    end
  end

  fn reload_from(cert_env, key_env) do
    let src = HttpServer.TlsPem(read_or_empty(env_str(cert_env)), read_or_empty(env_str(key_env)))
    match HttpServer.reload_tls(src) do
    Ok(_) -> "ok"
    Err(e) -> "err:" ++ e
    end
  end

  fn race(i) do
    if i >= 100 do ()
    else
      let _r = if i % 2 == 0 do reload_from("MARCH_TEST_A_CERT", "MARCH_TEST_A_KEY")
               else reload_from("MARCH_TEST_B_CERT", "MARCH_TEST_B_KEY") end
      sleep_ms(10)
      race(i + 1)
    end
  end

  fn router(conn) do
    match HttpServer.path_info(conn) do
    Cons("echo", Nil) -> conn |> HttpServer.text(200, "echo")
    Cons("slow", Nil) ->
      sleep_ms(1500)
      conn |> HttpServer.text(200, "slow")
    Cons("reload", Cons(which, Nil)) ->
      let r = if which == "a" do reload_from("MARCH_TEST_A_CERT", "MARCH_TEST_A_KEY")
              else if which == "b" do reload_from("MARCH_TEST_B_CERT", "MARCH_TEST_B_KEY")
              else reload_from("MARCH_TEST_A_CERT", "MARCH_TEST_B_KEY") end end
      conn |> HttpServer.text(200, r)
    Cons("race", Nil) ->
      let _t = Task.async(fn () -> race(0))
      conn |> HttpServer.text(200, "started")
    _ -> conn |> HttpServer.text(404, "Not Found")
    end
  end

  fn h2(server) do
    if env_str("MARCH_TEST_H2") == "1" do HttpServer.http2(server) else server end
  end

  fn configure(server) do
    if env_str("MARCH_TEST_WAIT") == "1" do HttpServer.tls_wait_for_cert(server) else server end
  end

  fn main() needs IO.NetListen, IO.Process, IO.NetConnect.TLS, IO.FileRead, IO.Spawn do
    Authority.must(HttpServer.new(env_int("MARCH_TEST_HTTP_PORT"))
    |> HttpServer.tls(HttpServer.TlsFiles(env_str("MARCH_TEST_CERT"), env_str("MARCH_TEST_KEY")))
    |> HttpServer.tls_poll_interval(1)
    |> configure()
    |> h2()
    |> HttpServer.plain_listener(env_int("MARCH_TEST_PLAIN_PORT"), [fn c -> HttpServer.text(c, 200, "plain")])
    |> HttpServer.plug(router)
    |> HttpServer.listen())
  end
end
|}

type rot = { rctx : Test_http_native.server_ctx; bundle : string; live_cert : string; live_key : string;
             a : pki; b : pki; c : pki; rplain : int }

let wait_serial (r : rot) label want ~within =
  let t0 = Unix.gettimeofday () in
  let rec go () =
    let got = served_leaf_serial ~port:r.rctx.port ~ca:r.bundle in
    if got = want then ()
    else if Unix.gettimeofday () -. t0 > within then
      r.rctx.bail (Printf.sprintf "%s: served %S, want %S after %.0fs" label got want within)
    else (Unix.sleepf 0.25; go ()) in
  go ()

let rot_get (r : rot) label path ~body =
  let fd = tls_connect_or_bail r.rctx ~ca:r.bundle () in
  r.rctx.send fd (r.rctx.request_bytes ~meth:"GET" ~path ~body:"" ~keep_alive:false);
  let pending = ref "" in
  let (st, b, _) = r.rctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 20.) in
  tls_close fd;
  if st <> 200 || not (body b) then r.rctx.bail (Printf.sprintf "%s: got %d %S" label st b);
  b

let r_poll_rotation (r : rot) =
  wait_serial r "poll_rotation (start)" (cert_serial r.a.cert) ~within:2.;
  let k = tls_connect_or_bail r.rctx ~ca:r.bundle () in
  let pending = ref "" in
  let ka () =
    r.rctx.send k (get_req "/echo");
    r.rctx.check_response "poll_rotation keep-alive" ~exp_status:200 ~exp_body:"echo"
      (r.rctx.read_response k pending ~deadline:(Unix.gettimeofday () +. 20.)) in
  ka ();
  atomic_copy ~src:r.b.key ~dst:r.live_key;
  atomic_copy ~src:r.b.cert ~dst:r.live_cert;
  wait_serial r "poll_rotation" (cert_serial r.b.cert) ~within:4.;
  ka ();                                    (* the old connection keeps working *)
  tls_close k;
  if not (contains (r.rctx.read_log ()) "installed certificate") then
    r.rctx.bail "poll_rotation: no `installed certificate` line on stderr"

let r_poll_refusal (r : rot) =
  let refused0 = count_sub (r.rctx.read_log ()) "refused certificate" in
  atomic_copy ~src:r.c.cert ~dst:r.live_cert;   (* C's cert with B's key *)
  Unix.sleepf 3.0;
  let got = served_leaf_serial ~port:r.rctx.port ~ca:r.bundle in
  if got <> cert_serial r.b.cert then
    r.rctx.bail (Printf.sprintf "poll_refusal: a mismatched pair replaced the certificate (served %S)" got);
  let refused = count_sub (r.rctx.read_log ()) "refused certificate" - refused0 in
  if refused <> 1 then
    r.rctx.bail (Printf.sprintf "poll_refusal: `refused certificate` logged %d times over 3 polls, want once" refused);
  atomic_copy ~src:r.c.key ~dst:r.live_key;
  wait_serial r "poll_refusal (fixed pair)" (cert_serial r.c.cert) ~within:4.

let r_reload_pem (r : rot) =
  ignore (rot_get r "reload_tls mismatched" "/reload/bad"
            ~body:(fun b -> contains b "err:" && contains b "do not match"));
  let got = served_leaf_serial ~port:r.rctx.port ~ca:r.bundle in
  if got <> cert_serial r.c.cert then
    r.rctx.bail (Printf.sprintf "reload_tls_pem: a refused reload changed the certificate (%S)" got);
  ignore (rot_get r "reload_tls b" "/reload/b" ~body:(fun b -> b = "ok"));
  wait_serial r "reload_tls_pem" (cert_serial r.b.cert) ~within:1.

let r_race (r : rot) =
  ignore (rot_get r "reload_race start" "/race" ~body:(fun b -> b = "started"));
  for i = 1 to 200 do
    ignore (rot_get r (Printf.sprintf "reload_race connection %d/200" i) "/echo" ~body:(fun b -> b = "echo"))
  done

let rotate_env ~dir ~live_cert ~live_key ~a ~b ~plain ~wait =
  [| "MARCH_TEST_CERT=" ^ live_cert; "MARCH_TEST_KEY=" ^ live_key;
     "MARCH_TEST_A_CERT=" ^ a.cert; "MARCH_TEST_A_KEY=" ^ a.key;
     "MARCH_TEST_B_CERT=" ^ b.cert; "MARCH_TEST_B_KEY=" ^ b.key;
     Printf.sprintf "MARCH_TEST_PLAIN_PORT=%d" plain;
     "MARCH_TEST_WAIT=" ^ (if wait then "1" else "0"); "MARCH_TEST_DIR=" ^ dir |]

let run_rotation ~mode ~evloop () =
  let dir = fresh_dir ("rot" ^ mode) in
  let a = make_pki ~dir ~name:"a" () and b = make_pki ~dir ~name:"b" ()
  and c = make_pki ~dir ~name:"c" () in
  let bundle = Filename.concat dir "bundle.pem" in
  write_text bundle (String.concat "" (List.map (fun p -> read_file_contents p.ca) [ a; b; c ]));
  let live_cert = Filename.concat dir "live-cert.pem" and live_key = Filename.concat dir "live-key.pem" in
  atomic_copy ~src:a.cert ~dst:live_cert;
  atomic_copy ~src:a.key ~dst:live_key;
  let plain = Test_http_native.pick_free_port () in
  let extra_env = Array.append (if evloop then [||] else [||])
      (rotate_env ~dir ~live_cert ~live_key ~a ~b ~plain ~wait:false) in
  Fun.protect ~finally:reap_s_clients (fun () ->
    Test_http_native.with_compiled_server ~extra_env ~variant:("rotation, " ^ mode)
      ~slug:("rot" ^ mode) ~evloop ~server_src:rotate_server_src (fun ctx ->
        let r = { rctx = ctx; bundle; live_cert; live_key; a; b; c; rplain = plain } in
        List.iter (fun (name, f) -> f r; assert_alive ctx name)
          [ ("poll_rotation", r_poll_rotation); ("poll_refusal_keeps_old", r_poll_refusal);
            ("reload_tls_pem", r_reload_pem); ("reload_race", r_race) ]))

let run_bootstrap ~mode ~evloop () =
  let dir = fresh_dir ("boot" ^ mode) in
  let a = make_pki ~dir ~name:"a" () in
  let live_cert = Filename.concat dir "live-cert.pem" and live_key = Filename.concat dir "live-key.pem" in
  let plain = Test_http_native.pick_free_port () in
  let extra_env = rotate_env ~dir ~live_cert ~live_key ~a ~b:a ~plain ~wait:true in
  Fun.protect ~finally:reap_s_clients (fun () ->
    Test_http_native.with_compiled_server ~extra_env ~ready_port:plain ~variant:("bootstrap, " ^ mode)
      ~slug:("boot" ^ mode) ~evloop ~server_src:rotate_server_src (fun ctx ->
        let pfd = connect_port ctx plain in
        ctx.send pfd (ctx.request_bytes ~meth:"GET" ~path:"/" ~body:"" ~keep_alive:false);
        let pending = ref "" in
        ctx.check_response "bootstrap plain listener" ~exp_status:200 ~exp_body:"plain"
          (ctx.read_response pfd pending ~deadline:(Unix.gettimeofday () +. 20.));
        close_quietly pfd;
        if not (port_refuses ctx.port) then
          ctx.bail "bootstrap_mode: the HTTPS port accepts connections before any certificate exists";
        atomic_copy ~src:a.key ~dst:live_key;
        atomic_copy ~src:a.cert ~dst:live_cert;
        let t0 = Unix.gettimeofday () in
        while port_refuses ctx.port do
          if Unix.gettimeofday () -. t0 > 4. then
            ctx.bail "bootstrap_mode: HTTPS port still closed 4s after the certificate appeared";
          Unix.sleepf 0.2
        done;
        let r = { rctx = ctx; bundle = a.ca; live_cert; live_key; a; b = a; c = a; rplain = plain } in
        ignore (rot_get r "bootstrap_mode first HTTPS request" "/echo" ~body:(fun b -> b = "echo"));
        assert_alive ctx "bootstrap_mode"))

let run_expired_startup ~mode ~evloop () =
  let dir = fresh_dir ("exp" ^ mode) in
  let old = make_pki ~dir ~name:"old" ~days:(-1) () in
  let plain = Test_http_native.pick_free_port () in
  let extra_env = rotate_env ~dir ~live_cert:old.cert ~live_key:old.key ~a:old ~b:old ~plain ~wait:false in
  Test_http_native.with_compiled_server ~extra_env ~variant:("expired startup, " ^ mode)
    ~slug:("exp" ^ mode) ~evloop ~server_src:rotate_server_src (fun ctx ->
      let t0 = Unix.gettimeofday () in
      while not (contains (ctx.read_log ()) "expired") && Unix.gettimeofday () -. t0 < 5. do
        Unix.sleepf 0.1 done;
      if not (contains (ctx.read_log ()) "expired") then
        ctx.bail "expired_at_startup: no warning naming the expired certificate";
      let got = served_leaf_serial ~port:ctx.port ~ca:old.ca in
      if got <> cert_serial old.cert then
        ctx.bail (Printf.sprintf "expired_at_startup: handshake did not serve the expired leaf (%S)" got);
      assert_alive ctx "expired_at_startup_serves")

(* ── Listeners: HttpServer.listener and per-listener ALPN ───────────────── *)

let listeners_server_src = {|mod HttpsListeners do
  needs IO.Process
  needs IO.NetListen
  needs IO.FileRead

  fn env_str(name) do
    match Authority.must(Process.env(name)) do
    Some(s) -> s
    None -> ""
    end
  end

  fn env_int(name) do
    match string_to_int(env_str(name)) do
    Some(n) -> n
    None -> 0
    end
  end

  fn router(conn) do
    match HttpServer.path(conn) do
    "/boom" -> panic("boom")
    "/slow" ->
      sleep_ms(1500)
      conn |> HttpServer.text(200, "slow")
    "/slower" ->
      sleep_ms(3000)
      conn |> HttpServer.text(200, "slow")
    "/slowbig" ->
      sleep_ms(3000)
      conn |> HttpServer.text(200, String.repeat("x", 300000))
    "/protocol" -> conn |> HttpServer.text(200, HttpServer.http_version(conn))
    -- the protocol as a handler that parked sees it
    "/protocol/slow" ->
      sleep_ms(50)
      conn |> HttpServer.text(200, HttpServer.http_version(conn))
    "/echo" -> conn |> HttpServer.text(200, "echo:" ++ HttpServer.req_body(conn))
    "/json" ->
      HttpCompress.response(conn |> HttpServer.json(200, String.repeat("{\"id\":1,\"name\":\"march\"},", 100)))
    "/hdr" ->
      let v = match HttpServer.get_req_header(conn, "x-probe") do
        Some(s) -> s
        None -> "none"
      end
      conn |> HttpServer.put_resp_header("x-answer", "yes") |> HttpServer.text(200, "hdr:" ++ v)
    _ -> conn |> HttpServer.text(200, "router:" ++ HttpServer.scheme(conn))
    end
  end

  fn plain(conn) do
    conn |> HttpServer.text(200, "plain:" ++ HttpServer.scheme(conn))
  end

  -- MARCH_TEST_CASE picks a set-up listen must refuse; empty: the good one.
  fn configure(server) do
    let tls_port = env_int("MARCH_TEST_TLS2_PORT")
    let clear_port = env_int("MARCH_TEST_CLEAR_PORT")
    match (if env_str("MARCH_TEST_CASE") == "h2stop" do "h2" else env_str("MARCH_TEST_CASE") end) do
    "dup_port" -> server |> HttpServer.listener(clear_port, HttpServer.Cleartext, [HttpServer.Http1])
                         |> HttpServer.listener(clear_port, HttpServer.Tls, [HttpServer.Http1])
    "dup_main" -> server |> HttpServer.listener(env_int("MARCH_TEST_HTTP_PORT"), HttpServer.Cleartext, [HttpServer.Http1])
    "no_protocols" -> server |> HttpServer.listener(clear_port, HttpServer.Cleartext, [])
    "h2" ->
      -- HTTP/2 three ways: over TLS by ALPN, cleartext by prior knowledge
      -- beside HTTP/1.1, and a cleartext port that speaks nothing else.
      server
      |> HttpServer.idle_timeout(env_int("MARCH_TEST_IDLE"))
      |> HttpServer.progress_timeout(3)
      |> HttpServer.tls(HttpServer.TlsFiles(env_str("MARCH_TEST_CERT"), env_str("MARCH_TEST_KEY")))
      |> HttpServer.http2()
      |> HttpServer.listener(tls_port, HttpServer.Tls, [HttpServer.Http2, HttpServer.Http1])
      |> HttpServer.listener(clear_port, HttpServer.Cleartext, [HttpServer.Http2, HttpServer.Http1])
      |> HttpServer.listener(env_int("MARCH_TEST_PLAIN_PORT"), HttpServer.Cleartext, [HttpServer.Http2])
    "tls_no_cert" -> server |> HttpServer.listener(tls_port, HttpServer.Tls, [HttpServer.Http1])
    "no_main_protocols" -> server |> HttpServer.protocols([])
    _ ->
      server
      |> HttpServer.tls(HttpServer.TlsFiles(env_str("MARCH_TEST_CERT"), env_str("MARCH_TEST_KEY")))
      |> HttpServer.listener(clear_port, HttpServer.Cleartext, [HttpServer.Http1])
      |> HttpServer.listener(tls_port, HttpServer.Tls, [HttpServer.Http1])
      |> HttpServer.plain_listener(env_int("MARCH_TEST_PLAIN_PORT"), [plain])
    end
  end

  -- MARCH_TEST_STATIC: a directory served under /static (unset: none).
  fn statics(server) do
    match env_str("MARCH_TEST_STATIC") do
    "" -> server
    root -> server |> HttpServer.plug(HttpStatic.serve_with_prefix(root, "/static"))
    end
  end

  fn main() needs IO.NetListen, IO.Process, IO.FileRead do
    Authority.must(HttpServer.new(env_int("MARCH_TEST_HTTP_PORT"))
    |> configure()
    |> statics()
    |> HttpServer.plug(router)
    |> HttpServer.listen())
  end
end
|}

(* The application protocol [openssl s_client] reports after a handshake
   offering [alpn] ("" when none was agreed); None when the handshake failed. *)
let alpn_negotiated ~port ~ca ~alpn =
  let ic = Unix.open_process_in (Printf.sprintf
      "openssl s_client -connect 127.0.0.1:%d -servername localhost -CAfile %s -alpn %s \
       -verify_return_error </dev/null 2>&1" port (Filename.quote ca) (Filename.quote alpn)) in
  let lines = ref [] in
  (try while true do lines := input_line ic :: !lines done with End_of_file -> ());
  ignore (Unix.close_process_in ic);
  let out = String.concat "\n" (List.rev !lines) in
  let prefix = "ALPN protocol: " in
  match List.find_opt (fun l -> String.length l >= String.length prefix
                                && String.sub l 0 (String.length prefix) = prefix) !lines with
  | Some l -> Some (String.trim (String.sub l (String.length prefix)
                                   (String.length l - String.length prefix)))
  | None -> if contains out "No ALPN negotiated" then Some "" else None

let get_body (ctx : Test_http_native.server_ctx) fd label ~body =
  ctx.send fd (ctx.request_bytes ~meth:"GET" ~path:"/" ~body:"" ~keep_alive:false);
  let pending = ref "" in
  ctx.check_response label ~exp_status:200 ~exp_body:body
    (ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 20.))

(* Three DISTINCT ports: each pick binds port 0 and closes it, so the kernel
   may hand the same number out twice, and the server refuses two listeners
   on one port. *)
(* Three ports, distinct from each other and from [taken]: the kernel may hand
   out the port [pick_free_port] gave before, once it is closed. *)
let listener_ports ?(taken = []) () =
  let rec p used =
    let n = Test_http_native.pick_free_port () in
    if List.mem n taken || List.mem n used then p used else n in
  let clear = p [] in
  let tls2 = p [ clear ] in
  let plain = p [ clear; tls2 ] in
  (clear, tls2, plain)

let listener_env ~pki ~clear ~tls2 ~plain ~case =
  [| "MARCH_TEST_CERT=" ^ pki.cert; "MARCH_TEST_KEY=" ^ pki.key;
     Printf.sprintf "MARCH_TEST_CLEAR_PORT=%d" clear;
     Printf.sprintf "MARCH_TEST_TLS2_PORT=%d" tls2;
     Printf.sprintf "MARCH_TEST_PLAIN_PORT=%d" plain;
     "MARCH_TEST_IDLE=" ^ (if case = "h2" then "2" else "30");
     "MARCH_TEST_CASE=" ^ case |]

(* Every kind of listener at once, on the event-loop server: the main TLS
   port, an extra cleartext and an extra TLS listener (both on the server's
   plugs), and plain_listener with its own; then ALPN on both TLS ports. *)
let test_listeners () =
  let dir = fresh_dir "listeners" in
  let pki = make_pki ~dir ~name:"a" () in
  let clear, tls2, plain = listener_ports () in
  let extra_env = listener_env ~pki ~clear ~tls2 ~plain ~case:"" in
  Fun.protect ~finally:reap_s_clients (fun () ->
    Test_http_native.with_compiled_server ~extra_env ~variant:"listeners, evloop"
      ~slug:"listeners" ~evloop:true ~server_src:listeners_server_src (fun ctx ->
        let fd = tls_connect_or_bail ctx ~ca:pki.ca () in
        get_body ctx fd "main TLS port" ~body:"router:https";
        tls_close fd;
        let fd = connect_port ctx clear in
        get_body ctx fd "extra cleartext listener" ~body:"router:http";
        close_quietly fd;
        let fd = tls_connect_or_bail ctx ~port:tls2 ~ca:pki.ca () in
        get_body ctx fd "extra TLS listener" ~body:"router:https";
        tls_close fd;
        let fd = connect_port ctx plain in
        get_body ctx fd "plain_listener keeps its own plugs" ~body:"plain:http";
        close_quietly fd;
        List.iter (fun port ->
          let check alpn want =
            let got = alpn_negotiated ~port ~ca:pki.ca ~alpn in
            if got <> Some want then
              ctx.bail (Printf.sprintf "port %d, client offers %s: ALPN %s, want %S" port alpn
                          (match got with Some s -> Printf.sprintf "%S" s | None -> "handshake failed")
                          want) in
          check "h2,http/1.1" "http/1.1";   (* an [Http1] listener never agrees to h2 *)
          check "h2" "")                    (* nothing in common: served without ALPN *)
          [ ctx.port; tls2 ];
        assert_alive ctx "listeners"))

(* Set-ups listen refuses before binding anything, each with a message
   naming the problem. *)
let test_listener_refusals () =
  match compile_src ~slug:"listeners_bad" listeners_server_src with
  | None -> ()
  | Some (dir, bin) ->
    let pki = make_pki ~dir ~name:"a" () in
    List.iter (fun (case, want) ->
      let main = Test_http_native.pick_free_port () in
      let clear, tls2, plain = listener_ports ~taken:[ main ] () in
      let env = Array.append [| Printf.sprintf "MARCH_TEST_HTTP_PORT=%d" main |]
          (listener_env ~pki ~clear ~tls2 ~plain ~case) in
      let st, out = run_capture ~env ~timeout:10. [| bin |] in
      (match st with
       | `Exited rc when rc <> 0 -> ()
       | st -> Alcotest.failf "%s: listen %s, want a refusal:\n%s" case (show_status st) out);
      if not (contains out want) then
        Alcotest.failf "%s: the refusal does not say %S:\n%s" case want out;
      List.iter (fun p ->
        if not (port_refuses p) then Alcotest.failf "%s: port %d is open after a refusal" case p)
        [ main; clear; tls2 ])
      [ ("dup_port", "is given to more than one listener");
        ("dup_main", "is given to more than one listener");
        ("no_protocols", "has no protocols");
        ("no_main_protocols", "the server's own port has no protocols");
        ("tls_no_cert", "is Tls, but the server has no certificate") ]

(* The thread-pool server serves one extra plain HTTP/1.1 listener at most,
   and no HTTP/2: it refuses either set-up at startup instead of serving part
   of it. *)
let test_listeners_pool_refuses () =
  match compile_src ~slug:"listeners_pool" listeners_server_src with
  | None -> ()
  | Some (dir, bin) ->
    let pki = make_pki ~dir ~name:"a" () in
    List.iter (fun case ->
      let main = Test_http_native.pick_free_port () in
      let clear, tls2, plain = listener_ports ~taken:[ main ] () in
      let env = Array.concat [ [| Printf.sprintf "MARCH_TEST_HTTP_PORT=%d" main; "MARCH_HTTP_EVLOOP=0" |];
                               listener_env ~pki ~clear ~tls2 ~plain ~case ] in
      let st, out = run_capture ~env ~timeout:10. [| bin |] in
      (match st with
       | `Exited rc when rc <> 0 -> ()
       | st -> Alcotest.failf "pool server, case %S: %s, want a refusal:\n%s" case (show_status st) out);
      if not (contains out "this server needs the event-loop server") then
        Alcotest.failf "the pool refusal does not explain itself (case %S):\n%s" case out)
      [ ""; "h2" ]

(* ── HTTP/2 (curl as the client) ──────────────────────────────────────── *)

(* Run curl with [args]; its stdout and stderr together.  A curl without
   HTTP/2 support fails the test: it is not a reason to pass. *)
let curl ~ctx args =
  let st, out = run_capture ~timeout:30. (Array.of_list ("curl" :: "-sS" :: args)) in
  (match st with
   | `Exited 0 -> ()
   | st -> (ctx : Test_http_native.server_ctx).bail
             (Printf.sprintf "curl %s: %s\n%s" (String.concat " " args) (show_status st) out));
  out

let curl_has_http2 () =
  let st, out = run_capture ~timeout:10. [| "curl"; "-V" |] in
  st = `Exited 0 && contains out "HTTP2"

(* One curl run, several transfers on one connection: each prints
   "<code> <version> <new connections>|<body>" ("2" is HTTP/2). *)
let fmt = "%{http_code} %{http_version} %{num_connects}|"

(* Open an h2c connection to [port], send the preface, an empty SETTINGS
   and a GOAWAY, then (once the server has had time to finish) a PING, and
   read to the end.  Error: the connection was reset, or never ended. *)
let h2_goaway_then_ping port =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> try Unix.close s with Unix.Unix_error _ -> ()) (fun () ->
    Unix.setsockopt_float s Unix.SO_RCVTIMEO 5.;
    Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
    let send str = ignore (Unix.write_substring s str 0 (String.length str)) in
    let zeros n = String.make n '\000' in
    send ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
          ^ "\000\000\000\004\000" ^ zeros 4                  (* SETTINGS *)
          ^ "\000\000\008\007\000" ^ zeros 4 ^ zeros 8);      (* GOAWAY, NO_ERROR *)
    Unix.sleepf 0.2;
    (try send ("\000\000\008\006\000" ^ zeros 4 ^ "h2-probe") (* PING *)
     with Unix.Unix_error _ -> ());
    Unix.sleepf 0.2;
    let buf = Bytes.create 4096 in
    let rec drain () =
      match Unix.read s buf 0 (Bytes.length buf) with
      | 0 -> Ok ()
      | _ -> drain ()
      | exception Unix.Unix_error (Unix.ECONNRESET, _, _) -> Error "connection reset by the server"
      | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
        Error "the server never closed the connection"
      | exception Unix.Unix_error (e, _, _) -> Error (Unix.error_message e)
    in
    drain ())

(* Raw h2c: send [waves] of requests on one connection, each wave a list of
   (stream id, path) written in one go after its delay, and return the
   stream ids in the order their response HEADERS arrived, with the
   seconds each took from the first write.  Header blocks are HPACK
   literals (no indexing, no Huffman), so no encoder is needed. *)
let h2_response_order port waves =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> try Unix.close s with Unix.Unix_error _ -> ()) (fun () ->
    Unix.setsockopt_float s Unix.SO_RCVTIMEO 10.;
    Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
    let send str = ignore (Unix.write_substring s str 0 (String.length str)) in
    let be n bytes = String.init bytes (fun i -> Char.chr ((n lsr (8 * (bytes - 1 - i))) land 0xff)) in
    let lit name value =
      "\000" ^ String.make 1 (Char.chr (String.length name)) ^ name
      ^ String.make 1 (Char.chr (String.length value)) ^ value in
    let headers sid path =
      let blk = lit ":method" "GET" ^ lit ":scheme" "http" ^ lit ":path" path ^ lit ":authority" "t" in
      be (String.length blk) 3 ^ "\001\005" ^ be sid 4 ^ blk in    (* END_STREAM|END_HEADERS *)
    let t0 = Unix.gettimeofday () in
    send ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" ^ "\000\000\000\004\000\000\000\000\000");
    let want = List.fold_left (fun n (_, reqs) -> n + List.length reqs) 0 waves in
    let pending = Buffer.create 4096 and got = ref [] in
    let buf = Bytes.create 65536 in
    let rec frames () =
      let b = Buffer.contents pending in
      if String.length b >= 9 then begin
        let len = (Char.code b.[0] lsl 16) lor (Char.code b.[1] lsl 8) lor Char.code b.[2] in
        if String.length b >= 9 + len then begin
          let sid = (Char.code b.[5] land 0x7f) lsl 24 lor (Char.code b.[6] lsl 16)
                    lor (Char.code b.[7] lsl 8) lor Char.code b.[8] in
          if b.[3] = '\001' then got := (sid, Unix.gettimeofday () -. t0) :: !got;
          Buffer.clear pending;
          Buffer.add_string pending (String.sub b (9 + len) (String.length b - 9 - len));
          frames ()
        end
      end in
    let read_some () =
      match Unix.read s buf 0 (Bytes.length buf) with
      | 0 -> false
      | n -> Buffer.add_subbytes pending buf 0 n; frames (); true
      | exception Unix.Unix_error _ -> false in
    let rec waves_go = function
      | [] -> ()
      | (delay, reqs) :: rest ->
        Unix.sleepf delay;
        send (String.concat "" (List.map (fun (sid, path) -> headers sid path) reqs));
        waves_go rest in
    waves_go waves;
    let rec loop () = if List.length !got < want && read_some () then loop () in
    loop ();
    List.rev !got)

(* Raw h2c: open a connection and send only PINGs, every 0.4 s.  The idle
   timeout (2 s here) must still end it: PING does not count as activity.
   Ok: the seconds until the server closed, after a GOAWAY. *)
let h2_idle_with_pings port =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> try Unix.close s with Unix.Unix_error _ -> ()) (fun () ->
    Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
    let send str = try ignore (Unix.write_substring s str 0 (String.length str)) with Unix.Unix_error _ -> () in
    let t0 = Unix.gettimeofday () in
    send ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" ^ "\000\000\000\004\000\000\000\000\000");
    let seen = Buffer.create 1024 and buf = Bytes.create 4096 in
    let rec go () =
      let t = Unix.gettimeofday () -. t0 in
      if t > 8. then Error "still open after 8 s of PINGs"
      else begin
        send ("\000\000\008\006\000\000\000\000\000" ^ "keepme!!");
        match Unix.select [ s ] [] [] 0.4 with
        | [], _, _ -> go ()
        | _ ->
          (match Unix.read s buf 0 (Bytes.length buf) with
           | 0 -> Ok (Unix.gettimeofday () -. t0, Buffer.contents seen)
           | n -> Buffer.add_subbytes seen buf 0 n; go ()
           | exception Unix.Unix_error (e, _, _) -> Error (Unix.error_message e))
      end in
    match go () with
    | Error e -> Error e
    | Ok (t, bytes) ->
      (* Frames from the server: look for a GOAWAY (type 7). *)
      let rec has_goaway off =
        off + 9 <= String.length bytes
        && (bytes.[off + 3] = '\007'
            || has_goaway (off + 9 + ((Char.code bytes.[off] lsl 16) lor (Char.code bytes.[off + 1] lsl 8)
                                      lor Char.code bytes.[off + 2]))) in
      if has_goaway 0 then Ok t else Error (Printf.sprintf "closed after %.1fs without a GOAWAY" t))

(* ── What a Conn knows of its connection ──────────────────────────────── *)

(* /who answers "<peer_addr> <scheme> <http_version>". /keep answers at once and
   hands its Conn to a task, which logs the same line after the connection is
   gone. *)
let metadata_server_src = {|mod ConnMetadata do
  needs IO.NetListen
  needs IO.Process
  needs IO.Console
  needs IO.Clock
  needs IO.Spawn

  fn env_int(name) do
    match Authority.must(Process.env(name)) do
    Some(s) -> match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn env_str(name) do
    match Authority.must(Process.env(name)) do
    Some(s) -> s
    None -> ""
    end
  end

  fn who(conn) do
    HttpServer.peer_addr(conn) ++ " " ++ HttpServer.scheme(conn) ++ " " ++ HttpServer.http_version(conn)
  end

  fn router(conn) do
    match HttpServer.path(conn) do
    "/keep" ->
      let _ = Task.async(fn () ->
        sleep_ms(1000)
        println("kept: " ++ who(conn)))
      conn |> HttpServer.text(200, "ok")
    _ -> conn |> HttpServer.text(200, who(conn))
    end
  end

  -- MARCH_TEST_CASE: "plain" (no TLS), "tls" (TLS on the main port), or
  -- "h2" (TLS and cleartext, each with HTTP/2 and HTTP/1.1).
  fn configure(server) do
    let files = HttpServer.TlsFiles(env_str("MARCH_TEST_CERT"), env_str("MARCH_TEST_KEY"))
    match env_str("MARCH_TEST_CASE") do
    "tls" -> server |> HttpServer.tls(files)
    "h2" ->
      server
      |> HttpServer.tls(files)
      |> HttpServer.http2()
      |> HttpServer.listener(env_int("MARCH_TEST_CLEAR_PORT"), HttpServer.Cleartext, [HttpServer.Http2, HttpServer.Http1])
    _ -> server
    end
  end

  fn main() needs IO.NetListen, IO.Process, IO.Console, IO.Clock, IO.Spawn do
    Authority.must(HttpServer.new(env_int("MARCH_TEST_HTTP_PORT"))
    |> configure()
    |> HttpServer.plug(router)
    |> HttpServer.listen())
  end
end
|}

(* The addresses a client on this machine can send from: two on Linux, where
   all of 127.0.0.0/8 is loopback, so that one client's address cannot pass
   for another's. *)
let client_addrs () =
  if Sys.file_exists "/proc/sys/kernel/ostype" then [ "127.0.0.1"; "127.0.0.2" ]
  else [ "127.0.0.1" ]

let test_conn_metadata ?(interpreted = false) ~slug ~evloop ~case () =
  if case = "h2" && not (curl_has_http2 ()) then
    Alcotest.fail "conn metadata: this curl has no HTTP/2 support (curl -V lists no HTTP2)";
  let dir = fresh_dir slug in
  let pki = make_pki ~dir ~name:"a" () in
  let clear, tls2, plain = listener_ports () in
  let extra_env = listener_env ~pki ~clear ~tls2 ~plain ~case in
  Test_http_native.with_compiled_server ~extra_env ~interpreted
    ~variant:("conn metadata, " ^ slug) ~slug ~evloop ~server_src:metadata_server_src (fun ctx ->
      let tls = [ "--cacert"; pki.ca; "--resolve"; Printf.sprintf "localhost:%d:127.0.0.1" ctx.port ] in
      let tls_url = Printf.sprintf "https://localhost:%d" ctx.port in
      let clear_url port = Printf.sprintf "http://127.0.0.1:%d" port in
      (* curl options, base URL, and what the server says after the address *)
      let transports = match case with
        | "plain" -> [ [ "--http1.1" ], clear_url ctx.port, "http HTTP/1.1" ]
        | "tls" -> [ tls @ [ "--http1.1" ], tls_url, "https HTTP/1.1" ]
        | _ ->
          [ tls @ [ "--http2" ], tls_url, "https HTTP/2";
            tls @ [ "--http1.1" ], tls_url, "https HTTP/1.1";
            [ "--http2-prior-knowledge" ], clear_url clear, "http HTTP/2";
            [ "--http1.1" ], clear_url clear, "http HTTP/1.1" ] in
      let clients = List.concat_map (fun (opts, url, says) ->
          List.map (fun ip -> (opts @ [ "--interface"; ip ], url, ip ^ " " ^ says)) (client_addrs ()))
          transports in
      (* Twice over: descriptors are reused between the rounds, by a client
         with another address on another transport. *)
      List.iter (fun (opts, url, want) ->
          let got = curl ~ctx (opts @ [ url ^ "/who" ]) in
          if got <> want then ctx.bail (Printf.sprintf "/who: got %S, want %S" got want))
        (clients @ List.rev clients);
      List.iter (fun (opts, url, _) -> ignore (curl ~ctx (opts @ [ url ^ "/keep" ]))) clients;
      (* Now other connections take the numbers of the closed ones. *)
      List.iter (fun (opts, url, _) -> ignore (curl ~ctx (opts @ [ url ^ "/who" ]))) (List.rev clients);
      let missing () = List.filter (fun (_, _, want) ->
          not (contains (ctx.read_log ()) ("kept: " ^ want ^ "\n"))) clients in
      let rec wait deadline =
        match missing () with
        | [] -> ()
        | (_, _, want) :: _ ->
          if Unix.gettimeofday () > deadline then
            ctx.bail (Printf.sprintf "no \"kept: %s\" in the log:\n%s" want (ctx.read_log ()));
          Unix.sleepf 0.1; wait deadline in
      wait (Unix.gettimeofday () +. 15.);
      assert_alive ctx "conn metadata")

let test_http2 () =
  if not (curl_has_http2 ()) then
    Alcotest.fail "http2: this curl has no HTTP/2 support (curl -V lists no HTTP2)";
  let dir = fresh_dir "h2" in
  let pki = make_pki ~dir ~name:"a" () in
  let clear, tls2, h2only = listener_ports () in
  let static_dir = Filename.concat dir "static" in
  Unix.mkdir static_dir 0o755;
  write_text (Filename.concat static_dir "app.css") "body { color: red }";
  write_text (Filename.concat static_dir "app.css.br") "BROTLI-COPY";
  let extra_env = Array.append (listener_env ~pki ~clear ~tls2 ~plain:h2only ~case:"h2")
      [| "MARCH_TEST_STATIC=" ^ static_dir |] in
  Test_http_native.with_compiled_server ~extra_env ~variant:"http2, evloop"
    ~slug:"h2" ~evloop:true ~server_src:listeners_server_src (fun ctx ->
      let expect label got want =
        if got <> want then ctx.bail (Printf.sprintf "%s:\n got  %S\n want %S" label got want) in
      let tls_url p path = Printf.sprintf "https://localhost:%d%s" p path in
      let clear_url p path = Printf.sprintf "http://127.0.0.1:%d%s" p path in
      let tls = [ "--cacert"; pki.ca; "--resolve"; Printf.sprintf "localhost:%d:127.0.0.1" tls2 ] in
      (* The server's own port, with HttpServer.http2: h2 by ALPN, and
         HTTP/1.1 for a client that asks for it. *)
      let tls_main = [ "--cacert"; pki.ca; "--resolve"; Printf.sprintf "localhost:%d:127.0.0.1" ctx.port ] in
      expect "h2 on the main port"
        (curl ~ctx (tls_main @ [ "--http2"; "-w"; "\n" ^ fmt; tls_url ctx.port "/"; tls_url ctx.port "/" ]))
        "router:https\n200 2 1|router:https\n200 2 0|";
      expect "HTTP/1.1 on the main port"
        (curl ~ctx (tls_main @ [ "--http1.1"; "-w"; "\n" ^ fmt; tls_url ctx.port "/" ]))
        "router:https\n200 1.1 1|";
      (* Over TLS: ALPN picks h2, and three requests share the connection. *)
      expect "h2 over TLS"
        (curl ~ctx (tls @ [ "--http2"; "-w"; "\n" ^ fmt;
                            tls_url tls2 "/"; tls_url tls2 "/"; tls_url tls2 "/" ]))
        "router:https\n200 2 1|router:https\n200 2 0|router:https\n200 2 0|";
      List.iter (fun path ->
          expect ("protocol over h2 " ^ path) (curl ~ctx (tls @ [ "--http2"; tls_url tls2 path ])) "HTTP/2";
          expect ("protocol over h2c " ^ path)
            (curl ~ctx [ "--http2-prior-knowledge"; clear_url clear path ]) "HTTP/2";
          expect ("protocol over HTTPS/1.1 " ^ path)
            (curl ~ctx (tls @ [ "--http1.1"; tls_url tls2 path ])) "HTTP/1.1";
          expect ("protocol over HTTP/1.1 " ^ path)
            (curl ~ctx [ "--http1.1"; clear_url clear path ]) "HTTP/1.1")
        [ "/protocol"; "/protocol/slow" ];
      (* A request body, and a request header in and a response header out. *)
      expect "h2 POST body"
        (curl ~ctx (tls @ [ "--http2"; "--data-binary"; "hello over h2"; tls_url tls2 "/echo" ]))
        "echo:hello over h2";
      expect "h2 headers"
        (curl ~ctx (tls @ [ "--http2"; "-i"; "-H"; "X-Probe: seen"; tls_url tls2 "/hdr" ])
         |> String.split_on_char '\n'
         |> List.filter (fun l -> contains l "x-answer" || contains l "hdr:" || contains l "HTTP/")
         |> List.map String.trim |> String.concat ";")
        "HTTP/2 200;x-answer: yes;hdr:seen";
      (* A handler that panics fails its own stream only: the connection
         carries on (the next transfer makes no new connection). *)
      expect "h2 handler panic"
        (curl ~ctx (tls @ [ "--http2"; "-w"; fmt; "-o"; "/dev/null"; tls_url tls2 "/boom";
                            "-o"; "/dev/null"; tls_url tls2 "/" ]))
        "500 2 1|200 2 0|";
      (* Cleartext: prior knowledge is HTTP/2, a plain request still HTTP/1.1. *)
      expect "h2c prior knowledge"
        (curl ~ctx [ "--http2-prior-knowledge"; "-w"; "\n" ^ fmt; clear_url clear "/"; clear_url clear "/" ])
        "router:http\n200 2 1|router:http\n200 2 0|";
      expect "HTTP/1.1 beside h2c"
        (curl ~ctx [ "--http1.1"; "-w"; "\n" ^ fmt; clear_url clear "/" ])
        "router:http\n200 1.1 1|";
      (* A large response crosses the client's flow-control window. *)
      let big = String.make 300_000 'x' in
      let body_file = Filename.concat dir "big.txt" in
      write_text body_file big;
      expect "h2 large body both ways"
        (curl ~ctx (tls @ [ "--http2"; "--data-binary"; "@" ^ body_file; tls_url tls2 "/echo" ]))
        ("echo:" ^ big);
      (* Binary bodies (every byte value, NULs included) come back byte for
         byte over HTTP/2 with TLS, h2c, and HTTP/1.1. *)
      let bin = String.init 65536 (fun i -> Char.chr ((i * 7919 + i / 256) land 255)) in
      let bin_file = Filename.concat dir "bin.dat" in
      write_text bin_file bin;
      let out_file = Filename.concat dir "bin.out" in
      let echo_binary label args =
        ignore (curl ~ctx (args @ [ "--data-binary"; "@" ^ bin_file; "-o"; out_file ]));
        let ic = open_in_bin out_file in
        let got = really_input_string ic (in_channel_length ic) in
        close_in ic;
        if got <> "echo:" ^ bin then
          ctx.bail (Printf.sprintf "%s: binary echo differs (%d bytes back, want %d)"
                      label (String.length got) (String.length bin + 5)) in
      echo_binary "binary over h2" (tls @ [ "--http2"; tls_url tls2 "/echo" ]);
      echo_binary "binary over h2c" [ "--http2-prior-knowledge"; clear_url clear "/echo" ];
      echo_binary "binary over HTTP/1.1" [ "--http1.1"; clear_url clear "/echo" ];
      (* HttpStatic and HttpCompress over HTTP/2. *)
      let headers_of out =
        String.split_on_char '\n' out |> List.map String.trim
        |> List.filter (fun l -> l <> "") in
      let has_line out line = List.mem line (headers_of out) in
      let css = curl ~ctx (tls @ [ "--http2"; "-i"; tls_url tls2 "/static/app.css" ]) in
      if not (has_line css "content-type: text/css" && has_line css "body { color: red }"
              && has_line css "vary: accept-encoding") then
        ctx.bail ("h2 static file: " ^ css);
      let css_br = curl ~ctx (tls @ [ "--http2"; "-i"; "-H"; "Accept-Encoding: br";
                                       tls_url tls2 "/static/app.css" ]) in
      if not (has_line css_br "content-encoding: br" && has_line css_br "BROTLI-COPY") then
        ctx.bail ("h2 static brotli sibling: " ^ css_br);
      let json_gz = curl ~ctx (tls @ [ "--http2"; "-sS"; "-D"; "-"; "-o"; "/dev/null";
                                        "-H"; "Accept-Encoding: gzip"; tls_url tls2 "/json" ]) in
      if not (has_line json_gz "content-encoding: gzip") then
        ctx.bail ("h2 compressed JSON: " ^ json_gz);
      let want_json = String.concat "" (List.init 100 (fun _ -> "{\"id\":1,\"name\":\"march\"},")) in
      expect "h2 compressed JSON decodes"
        (curl ~ctx (tls @ [ "--http2"; "--compressed"; tls_url tls2 "/json" ])) want_json;
      (* An HTTP/2-only cleartext port: h2c works, HTTP/1.1 is cut off. *)
      expect "h2-only port"
        (curl ~ctx [ "--http2-prior-knowledge"; clear_url h2only "/" ]) "router:http";
      let st, _ = run_capture ~timeout:10.
          [| "curl"; "-sS"; "--http1.1"; "--max-time"; "5"; clear_url h2only "/" |] in
      if st = `Exited 0 then ctx.bail "an HTTP/2-only port answered an HTTP/1.1 request";
      (* A client that says GOAWAY and then sends one more frame: the server
         finishes with a clean close, never a reset (closing with the late
         frame unread would reset, and a reset can destroy the server's own
         last frames before the client reads them). *)
      (match h2_goaway_then_ping h2only with
       | Ok () -> ()
       | Error e -> ctx.bail ("h2 GOAWAY then PING: " ^ e));
      (* A handler that parks holds up only its own stream.  32 requests in
         one write make one job: /slow first parks, and the other 31 are
         taken back and answered at once.  Then, with /slow parked again, a
         request sent later still gets its answer first. *)
      let show got =
        String.concat " " (List.map (fun (sid, t) -> Printf.sprintf "%d@%.2f" sid t) got) in
      let check_order label got ~slow ~n =
        if List.length got <> n then
          ctx.bail (Printf.sprintf "%s: %d of %d answers: %s" label (List.length got) n (show got));
        (match List.rev got with
         | (last, _) :: _ when last = slow -> ()
         | _ -> ctx.bail (Printf.sprintf "%s: /slow was not answered last: %s" label (show got)));
        List.iter (fun (sid, t) ->
            if sid <> slow && t > 1.0 then
              ctx.bail (Printf.sprintf "%s: stream %d waited %.2fs behind /slow: %s" label sid t (show got)))
          got in
      let fast = List.init 31 (fun i -> (2 * i + 3, "/")) in
      check_order "h2 take-back" (h2_response_order h2only [ (0., (1, "/slow") :: fast) ]) ~slow:1 ~n:32;
      (match h2_idle_with_pings h2only with
       | Ok t when t >= 1.5 && t < 5. -> ()
       | Ok t -> ctx.bail (Printf.sprintf "h2 idle: closed after %.2fs, want about 2s" t)
       | Error e -> ctx.bail ("h2 idle with PINGs: " ^ e));
      check_order "h2 jobs side by side"
        (h2_response_order h2only [ (0., [ (1, "/slow") ]); (0.3, [ (3, "/"); (5, "/echo") ]) ])
        ~slow:1 ~n:3;
      (* A client that leaves while its handlers are parked: the connection
         closes once they are back, and the server goes on serving. *)
      let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
      Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, h2only));
      let lit name value =
        "\000" ^ String.make 1 (Char.chr (String.length name)) ^ name
        ^ String.make 1 (Char.chr (String.length value)) ^ value in
      let blk = lit ":method" "GET" ^ lit ":scheme" "http" ^ lit ":path" "/slow" ^ lit ":authority" "t" in
      let frame sid = "\000\000" ^ String.make 1 (Char.chr (String.length blk)) ^ "\001\005\000\000\000"
                      ^ String.make 1 (Char.chr sid) ^ blk in
      let msg = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n\000\000\000\004\000\000\000\000\000"
                ^ frame 1 ^ frame 3 ^ frame 5 in
      ignore (Unix.write_substring s msg 0 (String.length msg));
      Unix.sleepf 0.3;
      Unix.close s;                             (* gone while /slow is parked *)
      Unix.sleepf 2.0;                          (* the handlers come back to a closed client *)
      expect "h2 after a client left mid-request"
        (curl ~ctx [ "--http2-prior-knowledge"; clear_url h2only "/" ]) "router:http";
      assert_alive ctx "http2")

(* SIGTERM with HTTP/2 connections open.  Each client must be told GOAWAY,
   get the answers it is owed in full, and see a clean end of the connection
   (a reset can destroy an answer still on its way); then the server exits. *)
let test_http2_stop () =
  let dir = fresh_dir "h2stop" in
  let pki = make_pki ~dir ~name:"a" () in
  let clear, tls2, h2only = listener_ports () in
  let extra_env = listener_env ~pki ~clear ~tls2 ~plain:h2only ~case:"h2stop" in
  Fun.protect ~finally:reap_s_clients (fun () ->
    Test_http_native.with_compiled_server ~extra_env ~variant:"http2 stop, evloop"
      ~slug:"h2stop" ~evloop:true ~server_src:listeners_server_src (fun ctx ->
        let need label t c = if not c then ctx.bail (Printf.sprintf "h2 stop, %s: %s" label (H2c.show t)) in
        let cleartext () = H2c.connect (connect_port ctx h2only) in
        let idle = cleartext () and slow = cleartext () and big = cleartext () and stuck = cleartext () in
        let tls = H2c.connect (tls_connect_or_bail ctx ~port:tls2 ~ca:pki.ca ~alpn:"h2" ()) in
        H2c.get idle 1 "/";
        need "idle, first answer" idle (H2c.wait idle ~within:10. (fun t -> H2c.finished t 1));
        H2c.get tls 1 "/";
        need "tls, first answer" tls (H2c.wait tls ~within:10. (fun t -> H2c.finished t 1));
        stuck.credit <- false;                    (* never opens the window again *)
        (* [tls] talks through s_client over a socketpair.  On Linux a frame
           still unread there when s_client exits turns its EOF into
           ECONNRESET, so send none after the last answer (4 bytes need no
           credit).  The cleartext connections check the server's own close. *)
        tls.credit <- false;
        H2c.get slow 1 "/slower"; H2c.get tls 3 "/slower";
        H2c.get big 1 "/slowbig"; H2c.get stuck 1 "/slowbig";
        Unix.sleepf 0.3;                          (* the handlers are parked now *)
        let t0 = Unix.gettimeofday () in
        let pid = match ctx.child_pid () with Some p -> p | None -> ctx.bail "h2 stop: no server pid" in
        Unix.kill pid Sys.sigterm;
        need "GOAWAY while the handler runs" slow
          (H2c.wait slow ~within:5. (fun t -> H2c.goaway t <> None) && not (H2c.finished slow 1));
        need "GOAWAY names the last stream" slow (H2c.goaway slow = Some (1, 0));
        (* Too late: refused, so the client knows it can send it elsewhere. *)
        H2c.get slow 3 "/";
        H2c.ping slow;
        let ends label t =
          ignore (H2c.wait t ~within:10. (fun _ -> false));
          need (label ^ ": GOAWAY and a clean end") t (H2c.goaway t <> None && t.H2c.ended = Some "eof") in
        ends "idle" idle;
        ends "slow" slow;
        need "slow answer" slow (H2c.ok slow 1 && H2c.body slow 1 = "slow");
        need "late request refused" slow (H2c.refused slow 3 && H2c.of_stream slow 3 1 = []);
        ends "tls" tls;
        need "tls slow answer" tls (H2c.ok tls 3 && H2c.body tls 3 = "slow");
        ends "big" big;
        need "big answer whole" big
          (H2c.finished big 1 && H2c.body big 1 = String.make 300_000 'x');
        (* A loop looks at the signal at least once a second, hence 3 s handlers.
           [stuck] stops taking its answer: the stop does not wait for it
           past progress_timeout (3 s here). *)
        let rec gone () =
          match ctx.child_status () with
          | `Exited 0 -> ()
          | `Alive when Unix.gettimeofday () -. t0 < 20. -> Unix.sleepf 0.05; gone ()
          | st -> ctx.bail ("h2 stop: 20 s after SIGTERM the server is " ^ ctx.describe_status st) in
        gone ();
        List.iter (fun t -> close_quietly t.H2c.fd) [ idle; slow; big; stuck ]))

(* reload_tls with HTTP/2 connections open: one idle, one with a handler
   parked across the swap.  Both keep working on the certificate they
   started with; a new connection gets the new one, and still h2. *)
let test_http2_reload () =
  let dir = fresh_dir "h2reload" in
  let a = make_pki ~dir ~name:"a" () and b = make_pki ~dir ~name:"b" () in
  let bundle = Filename.concat dir "bundle.pem" in
  write_text bundle (read_file_contents a.ca ^ read_file_contents b.ca);
  let plain = Test_http_native.pick_free_port () in
  let extra_env = Array.append [| "MARCH_TEST_H2=1" |]
      (rotate_env ~dir ~live_cert:a.cert ~live_key:a.key ~a ~b ~plain ~wait:false) in
  Fun.protect ~finally:reap_s_clients (fun () ->
    Test_http_native.with_compiled_server ~extra_env ~variant:"http2 reload_tls, evloop"
      ~slug:"h2reload" ~evloop:true ~server_src:rotate_server_src (fun ctx ->
        let need label t c = if not c then ctx.bail (Printf.sprintf "h2 reload, %s: %s" label (H2c.show t)) in
        let open_h2 ca = H2c.connect (tls_connect_or_bail ctx ~ca ~alpn:"h2" ()) in
        let answer label t sid path want =
          H2c.get t sid path;
          need label t (H2c.wait t ~within:10. (fun t -> H2c.finished t sid)
                        && H2c.ok t sid && H2c.body t sid = want) in
        (* Verified against CA a alone: these connections hold certificate a. *)
        let idle = open_h2 a.ca and busy = open_h2 a.ca in
        answer "idle before" idle 1 "/echo" "echo";
        answer "busy before" busy 1 "/echo" "echo";
        H2c.get busy 3 "/slow";
        Unix.sleepf 0.3;
        let admin = open_h2 a.ca in
        answer "reload over h2" admin 1 "/reload/b" "ok";
        need "the parked answer had not been sent yet" busy (not (H2c.finished busy 3));
        need "answer parked across the swap" busy
          (H2c.wait busy ~within:10. (fun t -> H2c.finished t 3) && H2c.body busy 3 = "slow");
        answer "busy after" busy 5 "/echo" "echo";
        answer "idle after" idle 3 "/echo" "echo";
        let got = served_leaf_serial ~port:ctx.port ~ca:bundle in
        if got <> cert_serial b.cert then
          ctx.bail (Printf.sprintf "h2 reload: a new connection was served %S" got);
        let fresh = open_h2 b.ca in
        answer "new connection, certificate b" fresh 1 "/echo" "echo";
        List.iter (fun t -> need "still open" t (t.H2c.ended = None && H2c.goaway t = None))
          [ idle; busy; admin; fresh ];
        assert_alive ctx "h2 reload"))

let rotation_modes = [ ("evloop", true); ("pool", false) ]

let suites =
  [ ( "https server (compiled, end-to-end)",
      [ Alcotest.test_case "config_errors" `Quick test_config_errors;
        Alcotest.test_case "listen_bad_cert_exits" `Quick test_listen_bad_cert_exits;
        Alcotest.test_case "importer_needs_unchanged" `Quick test_importer_needs_unchanged;
        Alcotest.test_case "listeners" `Quick test_listeners;
        Alcotest.test_case "listener_refusals" `Quick test_listener_refusals;
        Alcotest.test_case "listeners_pool_refuses" `Quick test_listeners_pool_refuses;
        Alcotest.test_case "conn metadata: event loop" `Quick
          (test_conn_metadata ~slug:"metaevloop" ~evloop:true ~case:"h2");
        Alcotest.test_case "conn metadata: thread pool, TLS" `Quick
          (test_conn_metadata ~slug:"metapooltls" ~evloop:false ~case:"tls");
        Alcotest.test_case "conn metadata: thread pool, cleartext" `Quick
          (test_conn_metadata ~slug:"metapool" ~evloop:false ~case:"plain");
        Alcotest.test_case "conn metadata: interpreter" `Quick
          (test_conn_metadata ~interpreted:true ~slug:"metainterp" ~evloop:false ~case:"plain");
        Alcotest.test_case "http2" `Quick test_http2;
        Alcotest.test_case "http2_stop" `Quick test_http2_stop;
        Alcotest.test_case "http2_reload" `Quick test_http2_reload;
      ]
      @ List.map (fun (mode, evloop, extra_env) ->
          Alcotest.test_case ("deadlines: " ^ mode) `Quick
            (run_deadlines ~mode ~evloop ~extra_env)) modes
      @ List.map (fun (mode, evloop, extra_env) ->
          Alcotest.test_case ("https: " ^ mode) `Quick
            (run_https ~mode ~evloop ~extra_env)) modes
      (* Not sequential mode: it serves one connection at a time by design,
         so a client behind a stalled one waits there. *)
      @ List.map (fun (mode, evloop) ->
          Alcotest.test_case ("wss lifetime: " ^ mode) `Quick
            (run_ws_lifetime ~mode ~evloop ~extra_env:[||])) rotation_modes
      @ List.concat_map (fun (mode, evloop) ->
          [ Alcotest.test_case ("rotation: " ^ mode) `Quick (run_rotation ~mode ~evloop);
            Alcotest.test_case ("bootstrap: " ^ mode) `Quick (run_bootstrap ~mode ~evloop);
            Alcotest.test_case ("expired startup: " ^ mode) `Quick (run_expired_startup ~mode ~evloop) ])
        rotation_modes ) ]
