(** TLS key-exchange groups: the hybrid post-quantum X25519MLKEM768 is offered
    first, it is what two March peers agree on, and the override works.

    Why both peers are March
    ────────────────────────
    The group two endpoints agree on depends on BOTH libraries. An
    [openssl s_server] peer would be whatever [openssl] is first on PATH, which
    on a macOS runner is LibreSSL and on Ubuntu 24.04 is OpenSSL 3.0, neither
    of which knows ML-KEM, while the compiled program links Homebrew's
    OpenSSL. So one compiled program plays both roles (MARCH_TLS_ROLE), and
    the two processes share the one OpenSSL under test.

    What is asserted
    ────────────────
    1. DEFAULT CONTEXTS, BOTH SIDES. When [Tls.post_quantum_available()] says
       the linked OpenSSL has ML-KEM, the default handshake agrees on
       X25519MLKEM768 on the client and on the server, and
       [Tls.is_post_quantum] is true. When it says not, the handshake still
       succeeds on a classical group and is_post_quantum is false: the
       fallback keeps old OpenSSLs working. Which branch ran is printed.
    2. THE OVERRIDE, a non-vacuity control: a client restricted with
       [Tls.set_groups(ctx, ["X25519"])] agrees on x25519 whatever the
       library. Without it, a [negotiated_group] that always answered the
       first configured group would pass (1).
    3. A BAD LIST IS AN ERROR and leaves the context usable: [set_groups]
       with an unknown name is Err.

    Skip policy: only a missing toolchain (compile_march_or_skip) or a missing
    [openssl] CLI to mint the throwaway certificate. *)

open Test_helpers

let probe_src =
  {|
mod TlsGroupsProbe do
  needs IO.NetConnect
  needs IO.NetListen
  needs IO.NetConnect.TLS
  needs IO.Console
  needs IO.Process
  needs IO.Spawn
  needs IO.Mut

  fn env_or(name, dflt) do
    match Authority.must(Process.env(name)) do
    Some(s) -> s
    None -> dflt
    end
  end

  fn env_int(name) do
    match string_to_int(env_or(name, "0")) do
    Some(n) -> n
    None -> 0
    end
  end

  fn show(o) do
    match o do
    Some(g) -> g
    None -> "none"
    end
  end

  -- Accept [n] connections; report the group of each completed handshake.
  -- The harness's readiness probe is one of them and fails the handshake.
  -- The last one is C4's: stay connected and silent (a read that ends when
  -- the client hangs up), so C4's reader has a live peer to park on. Only
  -- that one reads: a TLS 1.3 server's first read sends its session tickets,
  -- and C1/C2 have hung up by then.
  fn serve(l, ctx, n) do
    if n <= 0 do ()
    else
      match Socket.accept(l) do
      Err(e) -> Authority.ignore(println("S FAIL accept " ++ Socket.error_message(e)))
      Ok(s) ->
        match Tls.accept(s, ctx) do
        Ok(conn) ->
          println("S group=" ++ show(Tls.negotiated_group(conn))
                  ++ " pq=" ++ bool_to_string(Tls.is_post_quantum(conn)))
          if n == 1 do
            let _ = Tls.read(conn, 16)
            ()
          else () end
          Tls.close(conn)
        Err(e) ->
          println("S REFUSED " ++ Tls.error_to_string(e))
          let _ = Socket.close(s)
          ()
        end
        serve(l, ctx, n - 1)
      end
    end
  end

  fn client_config() do
    Tls.TlsConfig("", "", "", [], Tls.Tls12, false)
  end

  fn handshake(label, ctx, port) do
    match Authority.must(Socket.connect("127.0.0.1", port)) do
    Err(e) -> Authority.ignore(println(label ++ " FAIL connect " ++ Socket.error_message(e)))
    Ok(s) ->
      match Socket.set_recv_timeout(s, 5000) do
      _ -> ()
      end
      match Tls.connect(s, ctx, "127.0.0.1") do
      Ok(conn) ->
        println(label ++ " group=" ++ show(Tls.negotiated_group(conn))
                ++ " pq=" ++ bool_to_string(Tls.is_post_quantum(conn)))
        Tls.close(conn)
      Err(e) ->
        Authority.ignore(println(label ++ " FAIL handshake " ++ Tls.error_to_string(e)))
        let _ = Socket.close(s)
        ()
      end
    end
  end

  fn poll_c4(left) do
    let v = Vault.get_or(Authority.must(Vault.open("tls_c4")), "result", "")
    if v != "" do v
    else if left <= 0 do "still parked after 3 s"
    else
      sleep_ms(10)
      poll_c4(left - 10)
    end end
  end

  -- C4: Tls.close wakes a task parked in Tls.read on the same connection
  -- (ocap phase 2, R3). The server says nothing after the handshake, so the
  -- reader parks in SSL_read on the TCP fd; closing the TlsConn must end that
  -- read with Err(Closed) well inside the socket's 5 s read deadline.
  fn close_while_reading(ctx, port) do
    let _ : Vault(String) = Authority.must(Vault.new("tls_c4"))
    match Authority.must(Socket.connect("127.0.0.1", port)) do
    Err(e) -> Authority.ignore(println("C4 FAIL connect " ++ Socket.error_message(e)))
    Ok(s) ->
      match Socket.set_recv_timeout(s, 5000) do
      _ -> ()
      end
      match Tls.connect(s, ctx, "127.0.0.1") do
      Err(e) -> Authority.ignore(println("C4 FAIL handshake " ++ Tls.error_to_string(e)))
      Ok(conn) ->
        let t0 = sys_uptime_ms()
        let _reader = Task.async(fn () ->
          let r = Tls.read(conn, 16)
          let took = sys_uptime_ms() - t0
          let what = match r do
            Err(Tls.Closed) ->
              if took < 1000 do "woke closed" else "woke closed late " ++ int_to_string(took) end
            Err(e) -> "woke with " ++ Tls.error_to_string(e)
            Ok(d) -> "woke with data [" ++ d ++ "]"
          end
          Vault.set(Authority.must(Vault.open("tls_c4")), "result", what))
        sleep_ms(100)
        Tls.close(conn)
        Authority.ignore(println("C4 " ++ poll_c4(3000)))
      end
    end
  end

  fn client(port) do
    println("AVAIL " ++ bool_to_string(Tls.post_quantum_available()))
    match Authority.must(Tls.client_ctx(client_config())) do
    Err(_) -> Authority.ignore(println("C FAIL ctx"))
    Ok(ctx) ->
      handshake("C1", ctx, port)
      match Tls.set_groups(ctx, ["no-such-group"]) do
      Ok(_) -> Authority.ignore(println("C3 FAIL accepted a bogus group"))
      Err(_) -> Authority.ignore(println("C3 OK rejected"))
      end
      match Tls.set_groups(ctx, ["X25519"]) do
      Err(e) -> Authority.ignore(println("C2 FAIL set_groups " ++ Tls.error_to_string(e)))
      Ok(_) -> handshake("C2", ctx, port)
      end
      close_while_reading(ctx, port)
      Tls.ctx_free(ctx)
    end
  end

  -- Issue #1400: a context restricted to post-quantum groups must refuse a
  -- peer that can only do a classical exchange (P1: a TLS 1.2 RSA-only
  -- server, which ignores the group list), and still agree on the hybrid
  -- group with a TLS 1.3 peer that has it (P2, the control).
  -- P0, before the restriction, is the control that the RSA-only peer is up
  -- and speaks TLS 1.2 to a default context.
  fn pq_client(port) do
    println("AVAIL " ++ bool_to_string(Tls.post_quantum_available()))
    match Authority.must(Tls.client_ctx(client_config())) do
    Err(_) -> Authority.ignore(println("C FAIL ctx"))
    Ok(ctx) ->
      handshake("P0", ctx, env_int("MARCH_TLS_RSA_PORT"))
      match Tls.set_groups(ctx, ["X25519MLKEM768"]) do
      Err(e) -> Authority.ignore(println("P FAIL set_groups " ++ Tls.error_to_string(e)))
      Ok(_) ->
        handshake("P1", ctx, env_int("MARCH_TLS_RSA_PORT"))
        handshake("P2", ctx, port)
      end
      Tls.ctx_free(ctx)
    end
  end

  fn pq_server_groups(ctx) do
    if env_or("MARCH_TLS_PQ", "") == "1" do
      match Tls.set_groups(ctx, ["X25519MLKEM768"]) do
      Err(e) -> Authority.ignore(println("S FAIL set_groups " ++ Tls.error_to_string(e)))
      Ok(_) -> ()
      end
    else () end
  end

  fn main() needs IO.NetConnect, IO.NetListen, IO.Process, IO.Console, IO.Spawn, IO.Mut do
    let port = env_int("MARCH_TLS_PORT")
    let role = env_or("MARCH_TLS_ROLE", "client")
    if role == "pqclient" do pq_client(port)
    else if role == "server" do
      match Authority.must(Tls.server_ctx(Tls.server_config(env_or("MARCH_TLS_CERT", ""), env_or("MARCH_TLS_KEY", "")))) do
      Err(e) -> Authority.ignore(println("S FAIL ctx " ++ Tls.error_to_string(e)))
      Ok(ctx) ->
        pq_server_groups(ctx)
        match Authority.must(Socket.listen(port)) do
        Err(e) -> Authority.ignore(println("S FAIL listen " ++ Socket.error_message(e)))
        Ok(l) ->
          serve(l, ctx, env_int("MARCH_TLS_ACCEPTS"))
          let _ = Socket.close_listener(l)
          ()
        end
      end
    else client(port)
    end end
  end

end
|}

let contains hay needle =
  let nl = String.length needle and hl = String.length hay in
  let rec go i = i + nl <= hl && (String.sub hay i nl = needle || go (i + 1)) in
  nl = 0 || go 0

let read_file path =
  try
    let ic = open_in_bin path in
    Fun.protect ~finally:(fun () -> close_in_noerr ic)
      (fun () -> really_input_string ic (in_channel_length ic))
  with Sys_error _ -> ""

let free_port () =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt s Unix.SO_REUSEADDR true;
  Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  let port = match Unix.getsockname s with Unix.ADDR_INET (_, p) -> p | _ -> 0 in
  Unix.close s;
  port

(* Wait for the listener rather than sleeping a guessed amount.  The probe
   connection is one of the server's accepts (its handshake fails, which the
   server ignores). *)
let wait_bound port =
  let rec go n =
    n > 0 &&
    let c = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    match Unix.connect c (Unix.ADDR_INET (Unix.inet_addr_loopback, port)) with
    | () -> Unix.close c; true
    | exception Unix.Unix_error _ ->
      (try Unix.close c with Unix.Unix_error _ -> ());
      Thread.delay 0.1; go (n - 1)
  in
  go 100

let test_pq_groups () =
  let dir = Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march-tlsgroups-%d" (Unix.getpid ())) in
  (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  let cert = Filename.concat dir "cert.pem" and key = Filename.concat dir "key.pem" in
  let src = Filename.concat dir "probe.march" and bin = Filename.concat dir "probe.bin" in
  let s_out = Filename.concat dir "server.out" and c_out = Filename.concat dir "client.out" in
  let cleanup () =
    List.iter (fun f -> try Sys.remove f with Sys_error _ -> ())
      [cert; key; src; bin; s_out; c_out];
    (try Unix.rmdir dir with Unix.Unix_error _ -> ())
  in
  Fun.protect ~finally:cleanup @@ fun () ->
  let gen = Printf.sprintf
      "openssl req -x509 -newkey rsa:2048 -nodes -keyout %s -out %s -days 1 \
       -subj /CN=127.0.0.1 >/dev/null 2>&1" (Filename.quote key) (Filename.quote cert) in
  if Sys.command gen <> 0 then
    Printf.printf "  [skip] TLS groups probe: no openssl CLI to mint a certificate\n"
  else begin
    let oc = open_out src in
    output_string oc probe_src;
    close_out oc;
    match compile_march_or_skip ~main_exe:(find_main_exe ()) ~bin ~src () with
    | None -> ()
    | Some bin ->
      let port = free_port () in
      let common = [ Printf.sprintf "MARCH_TLS_PORT=%d" port ] in
      let env extra = Array.append (Unix.environment ()) (Array.of_list (common @ extra)) in
      (* readiness probe + C1 + C2 + C4 *)
      let s_fd = Unix.openfile s_out [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC] 0o600 in
      let server = Unix.create_process_env bin [| bin |]
          (env [ "MARCH_TLS_ROLE=server"; "MARCH_TLS_ACCEPTS=4";
                 "MARCH_TLS_CERT=" ^ cert; "MARCH_TLS_KEY=" ^ key ])
          Unix.stdin s_fd Unix.stderr in
      Unix.close s_fd;
      let stop_server () =
        (try Unix.kill server Sys.sigkill with Unix.Unix_error _ -> ());
        (try ignore (Unix.waitpid [] server) with Unix.Unix_error _ -> ())
      in
      Fun.protect ~finally:stop_server @@ fun () ->
      if not (wait_bound port) then
        Alcotest.failf "TLS groups probe: the March server never listened. Output:\n%s"
          (read_file s_out);
      Unix.putenv "MARCH_TLS_ROLE" "client";
      Unix.putenv "MARCH_TLS_PORT" (string_of_int port);
      (match run_with_timeout ~timeout_secs:30. ~stdout_file:c_out [| bin |] with
       | `Timeout -> Alcotest.failf "TLS groups client hung. Output:\n%s" (read_file c_out)
       | `Exited rc ->
         if rc <> 0 then Alcotest.failf "TLS groups client exited %d:\n%s" rc (read_file c_out));
      (* The server exits after its fourth accept; give it a moment to flush. *)
      let rec wait_exit n =
        if n > 0 then
          match Unix.waitpid [Unix.WNOHANG] server with
          | (0, _) -> Thread.delay 0.1; wait_exit (n - 1)
          | _ -> ()
          | exception Unix.Unix_error _ -> ()
      in
      wait_exit 50;
      let c = read_file c_out and s = read_file s_out in
      let ctx = Printf.sprintf "client:\n%s\nserver:\n%s" c s in
      let check what cond = Alcotest.(check bool) (what ^ "\n" ^ ctx) true cond in
      if contains c "C FAIL ctx" then
        Printf.printf "  [skip] TLS groups probe: no usable OpenSSL TLS context\n"
      else begin
        check "the bogus group list is rejected" (contains c "C3 OK rejected");
        check "Tls.close wakes a task parked in Tls.read with Err(Closed) within 1 s"
          (contains c "C4 woke closed\n");
        check "the X25519-only override agrees on x25519 (control)"
          (contains (String.lowercase_ascii c) "c2 group=x25519 pq=false");
        if contains c "AVAIL true" then begin
          check "client agrees on the hybrid post-quantum group"
            (contains c "C1 group=X25519MLKEM768 pq=true");
          check "server agrees on the hybrid post-quantum group"
            (contains s "S group=X25519MLKEM768 pq=true")
        end else begin
          Printf.printf
            "  [note] linked OpenSSL has no ML-KEM: asserting the classical fallback only\n";
          check "without ML-KEM the default handshake is classical and still succeeds"
            (contains c "C1 group=" && not (contains c "C1 FAIL")
             && not (contains c "C1 group=X25519MLKEM768"))
        end
      end
  end

(* ── Issue #1400: a post-quantum-only group list is enforced ───────────────

   [Tls.set_groups(ctx, ["X25519MLKEM768"])] documents itself as REQUIRING
   post-quantum key exchange.  The group list alone did not: TLS 1.2 RSA key
   exchange never consults it, so a peer limited to TLS 1.2 RSA completed a
   classical handshake.  The peers here:

   - an [openssl s_server -tls1_2 -cipher kRSA] (RSA key transport only, no
     group involved).  It must be real OpenSSL: LibreSSL's s_server does not
     serve this configuration, so [openssl_cli] looks past a LibreSSL on PATH
     for Homebrew's OpenSSL;
   - the probe's March server with its context restricted to ML-KEM;
   - an [openssl s_client -tls1_2 -cipher kRSA] against that server.

   Asserted:
   P0 (control)  a DEFAULT client context completes a handshake with the
                 RSA-only server, so the peer is up and P1's refusal is the
                 restriction, not a dead peer;
   P1            the PQ-restricted client refuses the RSA-only server;
   server side   the PQ-restricted March server refuses the TLS 1.2 RSA
                 s_client (it and the readiness probe are the two refusals,
                 and no handshake on it ends classical);
   P2 (control)  a PQ-restricted client and the PQ-restricted server agree on
                 X25519MLKEM768 over TLS 1.3, on both ends.

   Skip policy as above, plus: no OpenSSL (not LibreSSL) CLI, and a linked
   OpenSSL without ML-KEM (then set_groups itself must be the Err). *)

let openssl_cli () =
  let version cmd =
    match Unix.open_process_in (Filename.quote cmd ^ " version 2>/dev/null") with
    | ic ->
      let line = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      line
    | exception Unix.Unix_error _ -> ""
  in
  List.find_opt
    (fun c -> let v = version c in String.length v >= 8 && String.sub v 0 8 = "OpenSSL ")
    [ "openssl"; "/opt/homebrew/opt/openssl@3/bin/openssl"; "/usr/local/opt/openssl@3/bin/openssl" ]

(* Run [argv] with [env], stdin from /dev/null and stdout+stderr to [out];
   kill it after [secs]. *)
let spawn ~env ~out argv =
  let null = Unix.openfile "/dev/null" [ Unix.O_RDONLY ] 0 in
  let fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600 in
  let pid = Unix.create_process_env argv.(0) argv env null fd fd in
  Unix.close null;
  Unix.close fd;
  pid

let reap pid =
  (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
  (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ())

let wait_exit ~secs pid =
  let deadline = Unix.gettimeofday () +. secs in
  let rec go () =
    match Unix.waitpid [ Unix.WNOHANG ] pid with
    | 0, _ when Unix.gettimeofday () < deadline -> Thread.delay 0.05; go ()
    | 0, _ -> reap pid
    | _ -> ()
    | exception Unix.Unix_error _ -> ()
  in
  go ()

let count hay needle =
  let nl = String.length needle and hl = String.length hay in
  let rec go i n =
    if i + nl > hl then n
    else if String.sub hay i nl = needle then go (i + nl) (n + 1)
    else go (i + 1) n in
  if nl = 0 then 0 else go 0 0

let test_pq_required () =
  match openssl_cli () with
  | None -> Printf.printf "  [skip] PQ-required probe: no OpenSSL (not LibreSSL) CLI\n"
  | Some cli ->
  let dir = Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march-tlspqreq-%d" (Unix.getpid ())) in
  (try Unix.mkdir dir 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  let f name = Filename.concat dir name in
  let cert = f "cert.pem" and key = f "key.pem" and src = f "probe.march"
  and bin = f "probe.bin" and s_out = f "server.out" and c_out = f "client.out"
  and rsa_out = f "rsa_server.out" and sc_out = f "s_client.out" in
  let cleanup () =
    List.iter (fun p -> try Sys.remove p with Sys_error _ -> ())
      [ cert; key; src; bin; s_out; c_out; rsa_out; sc_out ];
    (try Unix.rmdir dir with Unix.Unix_error _ -> ())
  in
  Fun.protect ~finally:cleanup @@ fun () ->
  let gen = Printf.sprintf
      "%s req -x509 -newkey rsa:2048 -nodes -keyout %s -out %s -days 1 \
       -subj /CN=127.0.0.1 >/dev/null 2>&1"
      (Filename.quote cli) (Filename.quote key) (Filename.quote cert) in
  if Sys.command gen <> 0 then
    Printf.printf "  [skip] PQ-required probe: %s could not mint a certificate\n" cli
  else begin
    let oc = open_out src in
    output_string oc probe_src;
    close_out oc;
    match compile_march_or_skip ~main_exe:(find_main_exe ()) ~bin ~src () with
    | None -> ()
    | Some bin ->
      let rsa_port = free_port () and pq_port = free_port () in
      (* Drop inherited MARCH_TLS_* (test_pq_groups putenv's some). *)
      let inherited =
        List.filter (fun kv -> not (String.length kv >= 10 && String.sub kv 0 10 = "MARCH_TLS_"))
          (Array.to_list (Unix.environment ())) in
      let env extra = Array.of_list (inherited @ extra) in
      let rsa = spawn ~env:(env []) ~out:rsa_out
          [| cli; "s_server"; "-accept"; string_of_int rsa_port; "-cert"; cert; "-key"; key;
             "-tls1_2"; "-cipher"; "kRSA"; "-quiet" |] in
      Fun.protect ~finally:(fun () -> reap rsa) @@ fun () ->
      if not (wait_bound rsa_port) then
        Alcotest.failf "PQ-required probe: %s s_server never listened:\n%s" cli (read_file rsa_out);
      (* Accepts: readiness probe, the TLS 1.2 RSA s_client, then P2. *)
      let server = spawn ~out:s_out [| bin |]
          ~env:(env [ Printf.sprintf "MARCH_TLS_PORT=%d" pq_port; "MARCH_TLS_ROLE=server";
                      "MARCH_TLS_ACCEPTS=3"; "MARCH_TLS_PQ=1";
                      "MARCH_TLS_CERT=" ^ cert; "MARCH_TLS_KEY=" ^ key ]) in
      Fun.protect ~finally:(fun () -> reap server) @@ fun () ->
      if not (wait_bound pq_port) then
        Alcotest.failf "PQ-required probe: the March server never listened:\n%s" (read_file s_out);
      let sc = spawn ~env:(env []) ~out:sc_out
          [| cli; "s_client"; "-connect"; Printf.sprintf "127.0.0.1:%d" pq_port;
             "-tls1_2"; "-cipher"; "kRSA" |] in
      wait_exit ~secs:10. sc;
      let client = spawn ~out:c_out [| bin |]
          ~env:(env [ "MARCH_TLS_ROLE=pqclient"; Printf.sprintf "MARCH_TLS_PORT=%d" pq_port;
                      Printf.sprintf "MARCH_TLS_RSA_PORT=%d" rsa_port ]) in
      wait_exit ~secs:30. client;
      wait_exit ~secs:5. server;
      let c = read_file c_out and s = read_file s_out in
      let ctx = Printf.sprintf "client:\n%s\nserver:\n%s\ns_client:\n%s" c s (read_file sc_out) in
      let check what cond = Alcotest.(check bool) (what ^ "\n" ^ ctx) true cond in
      if contains c "C FAIL ctx" then
        Printf.printf "  [skip] PQ-required probe: no usable OpenSSL TLS context\n"
      else begin
        check "control: a default context completes TLS 1.2 RSA with the RSA-only peer"
          (contains c "P0 group=" && not (contains c "P0 FAIL"));
        if contains c "AVAIL true" then begin
          check "a PQ-restricted client refuses a TLS 1.2 RSA-only server"
            (contains c "P1 FAIL handshake" && not (contains c "P1 group="));
          check "a PQ-restricted server refuses a TLS 1.2 RSA-only client"
            (not (contains s "S FAIL set_groups") && count s "S REFUSED" >= 2
             && not (contains s "pq=false"));
          check "control: PQ-restricted client and server agree on X25519MLKEM768"
            (contains c "P2 group=X25519MLKEM768 pq=true"
             && contains s "S group=X25519MLKEM768 pq=true")
        end else begin
          Printf.printf
            "  [note] linked OpenSSL has no ML-KEM: asserting set_groups refuses the PQ list\n";
          check "without ML-KEM, set_groups([X25519MLKEM768]) is an Err"
            (contains c "P FAIL set_groups")
        end
      end
  end

let suites =
  [ ( "tls_groups",
      [ Alcotest.test_case "post-quantum key exchange by default (compiled)" `Slow
          test_pq_groups;
        Alcotest.test_case "a post-quantum-only group list refuses classical peers (#1400)" `Slow
          test_pq_required ] ) ]
