(** [HttpClient.with_connection] keeps the connection a retry opened.

    Inside the callback, a request that fails makes the transport reconnect.
    The requests after it must reuse that new connection.  They used to open
    one connection each: the callback held a [do_request] closure over the
    first socket, and the socket a retry opened was closed after the one
    request it served.  [HttpClient.request_on] now returns the connection to
    use next.

    The peer here is a thread in this process, so the same client program
    runs interpreted and compiled.  (A March program cannot be its own server
    in the interpreter: [Task.async] runs its function to the end before it
    returns, lib/eval/eval.ml [task_spawn].  The compiled-only twin with a
    March server is test/native/http_keepalive_reconnect_reuse.march.)

    The server closes the FIRST connection it accepts without answering, then
    answers keep-alive requests on each later connection until the client
    closes it.  What is asserted is the number of connections it accepted:
    three requests cost two (four before the fix), and nothing here depends
    on when a dropped handle is released. *)

open Test_helpers

(** Read from [c] until the buffer holds a full request head.  [None] on EOF,
    an error or a 5 s silence. *)
let read_head c =
  let buf = Buffer.create 256 in
  let chunk = Bytes.create 1024 in
  let has_head () =
    let s = Buffer.contents buf in
    let n = String.length s in
    let rec go i = i + 4 <= n && (String.sub s i 4 = "\r\n\r\n" || go (i + 1)) in
    go 0
  in
  let rec loop () =
    if has_head () then Some (Buffer.contents buf)
    else
      match Unix.read c chunk 0 (Bytes.length chunk) with
      | 0 -> None
      | n -> Buffer.add_subbytes buf chunk 0 n; loop ()
      | exception Unix.Unix_error _ -> None
  in
  loop ()

(** Answer body-less requests on [c] with their path, keep-alive, until the
    client closes the connection. *)
let serve_keepalive c =
  Unix.setsockopt_float c Unix.SO_RCVTIMEO 5.0;
  let rec loop () =
    match read_head c with
    | None -> ()
    | Some head ->
      let path =
        match String.split_on_char ' ' head with
        | _ :: p :: _ -> p
        | _ -> "?"
      in
      let resp =
        Printf.sprintf
          "HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: keep-alive\r\n\r\n%s"
          (String.length path) path
      in
      (match Unix.write_substring c resp 0 (String.length resp) with
       | _ -> loop ()
       | exception Unix.Unix_error _ -> ())
  in
  loop ();
  (try Unix.close c with Unix.Unix_error _ -> ())

(** A server that drops its first connection and serves the rest.  Returns
    its port, a reader for the number of connections accepted so far, and a
    stop function. *)
let dropping_server () =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt s Unix.SO_REUSEADDR true;
  Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen s 8;
  let port =
    match Unix.getsockname s with
    | Unix.ADDR_INET (_, p) -> p
    | _ -> Alcotest.fail "dropping_server: getsockname returned a non-inet address"
  in
  let accepted = Atomic.make 0 in
  let t =
    Thread.create
      (fun () ->
         try
           while true do
             let c, _ = Unix.accept s in
             let n = Atomic.fetch_and_add accepted 1 in
             if n = 0 then (try Unix.close c with Unix.Unix_error _ -> ())
             else serve_keepalive c
           done
         with Unix.Unix_error _ -> ())
      ()
  in
  ( port,
    (fun () -> Atomic.get accepted),
    fun () ->
      (try Unix.shutdown s Unix.SHUTDOWN_ALL with Unix.Unix_error _ -> ());
      (try Unix.close s with Unix.Unix_error _ -> ());
      (* Do not join: a thread parked in accept() would hold the suite. *)
      ignore t )

let client_src =
  {|
mod KeepaliveReuseClient do
  needs IO.NetConnect
  needs IO.Console
  needs IO.Process

  pfn port_from_env(name) do
    match Authority.must(Process.env(name)) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  pfn show(r) : String do
    match r do
    Ok(resp) -> int_to_string(Http.response_status_code(resp)) ++ " " ++ to_string(Http.response_body(resp))
    Err(_) -> "failed"
    end
  end

  pfn get(url : String, path : String) do
    match Http.get(url ++ path) do
    Ok(req) -> Http.set_body(req, "")
    Err(_) -> panic("bad url")
    end
  end

  fn main() needs IO.NetConnect, IO.Process, IO.Console do
    let url = "http://127.0.0.1:" ++ int_to_string(port_from_env("MARCH_TEST_KEEPALIVE_PORT"))
    let client = HttpClient.with_retry(HttpClient.new_client(), 1, 0)
    let r = HttpClient.with_connection(client, url, fn conn ->
      let (conn, r1) = HttpClient.request_on(conn, get(url, "/one"))
      let (conn, r2) = HttpClient.request_on(conn, get(url, "/two"))
      let (conn, r3) = HttpClient.request_on(conn, get(url, "/three"))
      HttpClient.close(conn)
      [show(r1), show(r2), show(r3)])
    match r do
    Ok(lines) -> println(string_join(lines, "\n"))
    Err(_) -> println("no connection")
    end
  end
end
|}

let read_file path =
  let ic = open_in_bin path in
  Fun.protect
    ~finally:(fun () -> close_in_noerr ic)
    (fun () -> really_input_string ic (in_channel_length ic))

(** Run the client against a fresh server, interpreted or compiled, and check
    its answers and the server's connection count. *)
let run_client ~compiled () =
  let main_exe = find_main_exe () in
  let slug = if compiled then "compiled" else "interpreted" in
  let base =
    Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march_keepalive_reuse_%s_%d" slug (Unix.getpid ()))
  in
  let src = base ^ ".march" and bin = base ^ ".bin" and out = base ^ ".out" in
  let oc = open_out src in
  output_string oc client_src;
  close_out oc;
  let cleanup () =
    List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ src; bin; out ]
  in
  Fun.protect ~finally:cleanup (fun () ->
      let argv =
        if compiled then
          Option.map (fun b -> [| b |]) (compile_march_or_skip ~main_exe ~bin ~src ())
        else Some [| main_exe; src |]
      in
      match argv with
      | None -> ()  (* no toolchain: compile_march_or_skip already reported it *)
      | Some argv ->
        let port, accepted, stop = dropping_server () in
        Fun.protect ~finally:stop (fun () ->
            (* run_with_timeout takes no environment; the child inherits ours. *)
            Unix.putenv "MARCH_TEST_KEEPALIVE_PORT" (string_of_int port);
            let result = run_with_timeout ~timeout_secs:60. ~stdout_file:out argv in
            let output = try read_file out with Sys_error _ -> "" in
            (match result with
             | `Timeout ->
               Alcotest.failf "%s client did not finish within 60s. Output so far:\n%s" slug output
             | `Exited rc ->
               if rc <> 0 then Alcotest.failf "%s client exited %d. Output:\n%s" slug rc output);
            Alcotest.(check string)
              (slug ^ ": all three requests are answered")
              "200 /one\n200 /two\n200 /three\n" output;
            Alcotest.(check int)
              (slug ^ ": the dropped connection plus ONE reused connection")
              2 (accepted ())))

let suites =
  [ ( "http_keepalive_reuse",
      [ Alcotest.test_case "interpreted: 3 requests after a drop cost 2 connections" `Quick
          (run_client ~compiled:false);
        Alcotest.test_case "compiled: 3 requests after a drop cost 2 connections" `Slow
          (run_client ~compiled:true) ] ) ]
