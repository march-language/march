(** End-to-end tests for the COMPILED March HTTP server.

    Why this file exists
    ────────────────────
    Three stacked bugs (fixed in "fix(runtime): compiled HTTP server serves
    requests again") took the compiled HTTP server from "works" to "panics on
    request 1", then "answers a well-formed 200 with an empty body", then
    "segfaults on request 2" — and none of it was noticed, because the only
    end-to-end test of the compiled server, [test/test_http_native.sh], was
    referenced by no dune rule and no CI workflow.  It was also too weak to
    have caught two of the three bugs even if it HAD been running.

    This file is the wired-up, strengthened replacement.  It is deliberately
    shaped around the exact ways the previous coverage failed.  Every property
    below corresponds to a bug that actually shipped — do not weaken one
    without understanding which outage it re-opens:

    1. COMPILED, at [--opt 2].  All three bugs were compiled-only: the
       interpreter served the very same program correctly the whole time, and
       every interpreted `http_server` test in test_stdlib_suite.ml stayed
       green throughout the outage.  An interpreted HTTP test has zero value
       as a guard here.

    2. MANY requests against ONE server process.  Bug 3 (a closure refcount
       dropped at the C→March boundary) freed the pipeline closure after
       exactly two calls: request 1 succeeded, request 2 segfaulted.  A
       one-request-per-server test passes cleanly against a fatally broken
       server.  This makes ~65 requests per server.

    3. Assertions on the RESPONSE BODY, not just the status.  Bug 2 (a boxed
       vs. raw Bool) made every fresh conn read as already-halted, so the plug
       pipeline never ran and the server answered a perfectly well-formed
       `HTTP/1.1 200 OK` with `Content-Length: 0`.  A status-only assertion is
       green against that.  Two of the routes here echo request-derived data,
       so the body cannot be satisfied by any constant response.

    4. An explicit LIVENESS assertion on the server process, reporting its
       exit status / fatal signal when it died.  Bug 3's segfault was silent:
       exit 139, nothing on stderr, connection simply refused.

    5. BOTH server implementations.  [MARCH_HTTP_EVLOOP=1] selects a
       completely separate code path (runtime/march_http_evloop.c,
       SO_REUSEPORT + kqueue/epoll, one thread per core) which carried its own
       copy of the bug-3 call site and was broken identically.  Keep-alive and
       pipelined requests on a single connection are exercised on both, since
       the evloop path batches pipelined requests through the pipeline
       closure in a tight loop — the most refcount-sensitive shape there is.

    Skip policy
    ───────────
    The ONLY legitimate skip is a genuinely absent toolchain — no clang on
    PATH — and that decision is made by [compile_march_or_skip], which is the
    same tool-absence ledger the rest of the compiled-regression suite uses.
    Anything else (compile failure, server that never binds, wrong body, dead
    process, timeout) is a loud FAILURE.  "Vacuous green" is precisely the
    failure mode that let this outage ship; there is no code path in this file
    that turns a broken server into a pass or a skip.

    Every wait is bounded.  A hung server must fail this test in bounded time,
    never wedge the suite. *)

open Test_helpers

(* ── Small HTTP/1.1 client (no curl dependency, full timeout control) ──── *)

(** Index of [needle] in [hay] at or after [from], if present. *)
let find_from hay needle from =
  let nl = String.length needle and hl = String.length hay in
  if nl = 0 then Some from
  else begin
    let res = ref None in
    let i = ref (max 0 from) in
    while !res = None && !i <= hl - nl do
      if String.sub hay !i nl = needle then res := Some !i else incr i
    done;
    !res
  end

(** The March source served by both variants.  Three of the four routes
    produce distinct non-empty bodies and one of them ECHOES the request
    body, so no constant/empty response can satisfy the assertions.  The
    listen port comes from the environment so a port collision can be retried
    without recompiling (and so two variants share one CAS entry). *)
let server_src = {|mod HttpNativeE2e do

  needs IO.Process
  needs IO.NetListen

  fn router(conn) do
    match (HttpServer.method(conn), HttpServer.path_info(conn)) do
    (:get, Nil) -> conn |> HttpServer.text(200, "Hello from compiled March!")
    (:head, Nil) -> conn |> HttpServer.text(200, "")
    (:get, Cons("ping", Nil)) -> conn |> HttpServer.text(200, "pong")
    (:head, Cons("ping", Nil)) ->
      conn |> HttpServer.put_resp_header("Content-Length", "4")
           |> HttpServer.text(200, "pong")
    (:get, Cons("live", Nil)) -> conn |> HttpServer.text(200, int_to_string(live_allocs()))
    (:post, Cons("echo", Nil)) -> conn |> HttpServer.text(200, HttpServer.req_body(conn))
    _ -> conn |> HttpServer.text(404, "Not Found")
    end
  end

  fn port_from_env() do
    match Authority.must(Process.env("MARCH_TEST_HTTP_PORT")) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn main() needs IO.NetListen, IO.Process do
    let port = port_from_env()
    if port == 0 do
      Authority.ignore(Process.exit(2))
    else
      Authority.must(HttpServer.new(port)
      |> HttpServer.plug(router)
      |> HttpServer.listen())
    end
  end

end
|}

(** Ask the kernel for a currently-unused loopback port (bind to :0, read it
    back, release it).  Beats a fixed or pid-derived port: concurrent March
    sessions habitually hold 8080 and the 21000/25000 ranges the interpreted
    HTTP tests derive from their pid.  There is an unavoidable
    release-to-rebind window, so the caller retries on a bind failure. *)
let pick_free_port () =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> try Unix.close s with _ -> ()) (fun () ->
    Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    match Unix.getsockname s with
    | Unix.ADDR_INET (_, p) -> p
    | _ -> Alcotest.fail "pick_free_port: getsockname returned a non-inet address")

(* ── The shared exercise, run once per server implementation ───────────── *)

type child_status = [ `Alive | `Exited of int | `Signaled of int | `Stopped of int ]
type server_ctx = {
  port            : int;
  bail            : 'a. string -> 'a;
  child_pid       : unit -> int option;
  child_status    : unit -> child_status;
  describe_status : child_status -> string;
  connect_or_bail : string -> Unix.file_descr;
  send            : Unix.file_descr -> string -> unit;
  request_bytes   : meth:string -> path:string -> body:string -> keep_alive:bool -> string;
  read_response   : ?head_only:bool -> Unix.file_descr -> string ref -> deadline:float ->
                    int * string * string;
  check_response  : string -> exp_status:int -> exp_body:string -> int * string * string -> unit;
  read_log        : unit -> string;   (* the server's stdout+stderr so far *)
}

(* [on_cpu]: start the server pinned to that one CPU, through taskset(1)
   (Linux only). *)
let with_compiled_server ?(extra_env = [||]) ?ready_port ?(interpreted = false) ?on_cpu
    ~variant ~slug ~evloop ~server_src (k : server_ctx -> unit) =
  (* Without this, writing to a socket whose peer has just crashed kills THIS
     process with SIGPIPE — the test would die instead of reporting the dead
     server, which is the whole point of the exercise.  Ignoring it turns the
     same event into an EPIPE we can describe. *)
  ignore (Sys.signal Sys.sigpipe Sys.Signal_ignore);
  let main_exe = find_main_exe () in
  let root = march_project_root () in
  (* [slug], not [variant]: the build directory ends up spliced unquoted into
     the compiler's own clang command line, so a space or paren in the path
     is a shell syntax error at link time.  (Found the hard way — the pretty
     variant name worked only for as long as the CAS was serving a cached
     binary and clang was never actually invoked.) *)
  let tmp = Filename.temp_file ("march_http_e2e_" ^ slug) "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "srv.march" in
  let oc = open_out src in
  output_string oc server_src;
  close_out oc;
  let bin = Filename.concat tmp "srv" in
  let log_path = Filename.concat tmp "srv.log" in

  (* --opt 2 is not decoration: the bugs this guards are codegen/runtime
     interactions, and an unoptimized build is not the build users ship.  The
     env prefix is what selects the event-loop implementation; it is already
     part of the CAS cache key (bin/main.ml's cas_flags), so the two variants
     cannot collide on one cached binary. *)
  let cmd_prefix =
    Printf.sprintf "cd %s && %s" (Filename.quote root)
      (if evloop then "MARCH_HTTP_EVLOOP=1 " else "")
  in
  (* [interpreted]: run [src] under the interpreter (`march srv.march`), whose
     HTTP server is a separate OCaml implementation (lib/eval/eval_net.ml).
     Nothing is compiled, so there is nothing to skip. *)
  let compiled =
    if interpreted then Some main_exe
    else compile_march_or_skip ~cmd_prefix ~extra_args:"--opt 2" ~main_exe ~bin ~src () in
  match compiled with
  | None -> ()  (* legitimate, counted skip: no clang on PATH.  The ONLY skip. *)
  | Some bin ->
  let argv = if interpreted then [| bin; src |] else [| bin |] in
  let prog, argv = match on_cpu with
    | None -> bin, argv
    | Some cpu ->
      "taskset", Array.append [| "taskset"; "-c"; string_of_int cpu |] argv in

  (* ── Server process lifecycle ───────────────────────────────────────── *)
  let child = ref None in                 (* Some pid while unreaped *)
  let final_status = ref None in          (* Some status once reaped *)
  let read_log () =
    try
      let ic = open_in_bin log_path in
      let n = in_channel_length ic in
      let s = really_input_string ic n in
      close_in ic; s
    with _ -> "(server log unavailable)"
  in
  let describe_status = function
    | `Alive -> "still running"
    | `Exited rc ->
      Printf.sprintf "exited with status %d%s" rc
        (* A crashing March binary is usually reaped as a plain exit with the
           shell's 128+signal encoding rather than WSIGNALED, so spell it out:
           139 = 128+11 is the request-2 closure-refcount SIGSEGV's signature. *)
        (if rc > 128 && rc < 128 + 32 then
           Printf.sprintf " (= 128 + signal %d — the process CRASHED)" (rc - 128)
         else if rc = 0 then " (clean exit — but a listening server must not \
                              exit at all while requests are in flight)"
         else "")
    | `Signaled s ->
      Printf.sprintf "was KILLED BY SIGNAL %d%s" s
        (if s = Sys.sigsegv then " (SIGSEGV — this is the shape of the \
                                  request-2 closure-refcount crash)"
         else if s = Sys.sigbus then " (SIGBUS)"
         else if s = Sys.sigabrt then " (SIGABRT)" else "")
    | `Stopped s -> Printf.sprintf "was stopped by signal %d" s
  in
  (* Poll the child without blocking.  Once reaped the status is remembered,
     because a second waitpid would raise ECHILD. *)
  let child_status () =
    match !final_status with
    | Some st -> st
    | None ->
      (match !child with
       | None -> `Exited (-1)
       | Some pid ->
         (match Unix.waitpid [ Unix.WNOHANG ] pid with
          | 0, _ -> `Alive
          | _, Unix.WEXITED rc -> child := None; final_status := Some (`Exited rc); `Exited rc
          | _, Unix.WSIGNALED s -> child := None; final_status := Some (`Signaled s); `Signaled s
          | _, Unix.WSTOPPED s -> `Stopped s
          | exception Unix.Unix_error (Unix.ECHILD, _, _) ->
            child := None; final_status := Some (`Exited (-1)); `Exited (-1)))
  in
  let cleanup () =
    (match !child with
     | None -> ()
     | Some pid ->
       (try Unix.kill pid Sys.sigkill with _ -> ());
       (try ignore (Unix.waitpid [] pid) with _ -> ());
       child := None)
  in
  Fun.protect ~finally:cleanup (fun () ->

  (* Every failure carries the variant, the server's own stderr, and the
     process's current state — the three things that were missing when this
     broke silently. *)
  let bail (msg : string) =
    Alcotest.failf
      "[compiled HTTP server: %s] %s\n\
       server process: %s\n\
       --- server stdout/stderr (%s) ---\n%s"
      variant msg (describe_status (child_status ())) log_path (read_log ())
  in

  (* ── Start, with bounded readiness wait and port-collision retry ─────── *)
  let port = ref 0 in
  (* Ports the caller already handed the server in [extra_env]
     (`MARCH_TEST_<NAME>_PORT=<n>`): the main port must not be one of them.
     Each was picked by binding port 0 and closing, so the kernel can hand the
     same number out again here, and the server then refuses to start ("port
     N is given to more than one listener"), which is not a clash the retry
     below can see (CI run 51159193661). *)
  let reserved =
    Array.to_list extra_env
    |> List.filter_map (fun kv ->
        match String.index_opt kv '=' with
        | Some i when String.starts_with ~prefix:"MARCH_TEST_" kv
                      && String.ends_with ~suffix:"_PORT" (String.sub kv 0 i) ->
          int_of_string_opt (String.sub kv (i + 1) (String.length kv - i - 1))
        | _ -> None) in
  let rec fresh_port () =
    let p = pick_free_port () in
    if List.mem p reserved then fresh_port () else p in
  let start_once () =
    port := fresh_port ();
    let log_fd =
      Unix.openfile log_path [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
    (* Select the implementation AT RUN TIME, explicitly, for BOTH variants.
       The event loop is now the default, so the thread-pool case must force
       MARCH_HTTP_EVLOOP=0 -- otherwise both cases would silently exercise the
       same server and this suite's whole point (covering both code paths)
       would evaporate into vacuous green.  Do not "simplify" this by relying
       on the default for either arm. *)
    let env =
      Array.append (Unix.environment ())
        [| Printf.sprintf "MARCH_TEST_HTTP_PORT=%d" !port
         ; (if evloop then "MARCH_HTTP_EVLOOP=1" else "MARCH_HTTP_EVLOOP=0") |]
      |> fun base -> Array.append base extra_env in
    let pid =
      Unix.create_process_env prog argv env Unix.stdin log_fd log_fd in
    Unix.close log_fd;
    child := Some pid;
    final_status := None
  in
  (* Generous but ALWAYS bounded: this machine can be heavily loaded, but a
     hung server must fail in finite time rather than wedge the suite. *)
  let ready_timeout = 90.0 in
  let addr () = Unix.ADDR_INET (Unix.inet_addr_loopback, !port) in
  (* Readiness is a connect to the main port, or to [ready_port] for a
     server whose main port is deliberately not bound yet. *)
  let ready_addr () = match ready_port with
    | Some p -> Unix.ADDR_INET (Unix.inet_addr_loopback, p)
    | None -> addr () in
  let try_connect () =
    let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    match Unix.connect s (ready_addr ()) with
    | () -> (try Unix.close s with _ -> ()); true
    | exception Unix.Unix_error _ -> (try Unix.close s with _ -> ()); false
  in
  (* A child that dies during startup is a port collision ONLY if it said so.
     Anything else is a real startup crash and must fail loudly. *)
  let died_of_port_collision () =
    let l = String.lowercase_ascii (read_log ()) in
    find_from l "tcp_listen" 0 <> None
    || find_from l "address already in use" 0 <> None
    || find_from l "no event-loop threads started" 0 <> None
    || find_from l "listener[0] failed" 0 <> None
  in
  let rec start_with_retry attempts_left =
    start_once ();
    let deadline = Unix.gettimeofday () +. ready_timeout in
    let rec poll () =
      if try_connect () then ()
      else
        match child_status () with
        | `Alive ->
          if Unix.gettimeofday () >= deadline then
            bail (Printf.sprintf
              "server never accepted a connection on 127.0.0.1:%d within %.0fs \
               (process is still running — it hung before or during listen)"
              !port ready_timeout)
          else (Unix.sleepf 0.05; poll ())
        | st ->
          (* Exited before serving.  Retry only for a diagnosed port clash. *)
          if attempts_left > 0 && died_of_port_collision () then
            start_with_retry (attempts_left - 1)
          else
            bail (Printf.sprintf
              "server process died during startup on port %d without ever \
               accepting a connection (%s). This is NOT a tool-absence skip: \
               the binary compiled, it simply does not run."
              !port (describe_status st))
    in
    poll ()
  in
  start_with_retry 4;

  (* PROVE the requested implementation is the one that actually started.
     Forcing MARCH_HTTP_EVLOOP above is necessary but not sufficient: if the
     runtime selector regressed, both variants would quietly run the same
     server and every assertion below would still pass.  The server announces
     itself on stderr, so check it.  ("(event-loop)" appears only in the
     event-loop banner; the pool prints "HTTP thread pool started".)

     WAIT for the banner rather than sampling the log once.  A successful
     connect does not imply the banner has been written: the thread-pool path
     binds and listen()s first, and only then calls march_http_pool_start,
     which is what prints "HTTP thread pool started"
     (runtime/march_http.c:2188, reached from the serve path at :2314).  A
     client can therefore complete a TCP handshake out of the listen backlog
     strictly before the banner exists, so the poll above can return with an
     EMPTY log.  That is not load-dependent -- the window is unconditional --
     and it reddened main's Linux leg on 2026-09-04 (run 33916841033) with
     "asked for the THREAD POOL but the server did not announce it" over a
     log containing nothing at all.

     Reading it as a missing banner rather than an unwritten one is the trap
     this comment exists to stop: the diagnostic accuses the runtime selector,
     and the selector was fine. An EMPTY log means "not yet"; a log carrying
     the OTHER variant's banner is the real regression, and still fails
     below. *)
  let banner_deadline = Unix.gettimeofday () +. 30.0 in
  (* The pool's sequential variant (MARCH_HTTP_SEQUENTIAL) starts no pool;
     it announces "(sequential)" instead. *)
  let sequential = Array.mem "MARCH_HTTP_SEQUENTIAL=1" extra_env in
  let want =
    if evloop then "(event-loop)" else if sequential then "(sequential)" else "thread pool" in
  let rec await_banner () =
    let b = read_log () in
    if find_from b want 0 <> None then b
    else if Unix.gettimeofday () >= banner_deadline then b
    else (Unix.sleepf 0.05; await_banner ())
  in
  let banner = if interpreted then "" else await_banner () in
  let saw_evloop = find_from banner "(event-loop)" 0 <> None in
  let saw_pool   = find_from banner want 0 <> None in
  (* The interpreter's server is neither: it announces no implementation. *)
  if not interpreted then begin
  if evloop && not saw_evloop then
    bail "asked for the EVENT LOOP but the server did not announce it — the \
          runtime implementation selector (march_http_evloop_enabled) is \
          broken, and both variants of this suite are testing one server";
  if (not evloop) && not saw_pool then
    bail "asked for the THREAD POOL but the server did not announce it — the \
          runtime implementation selector (march_http_evloop_enabled) is \
          broken, and both variants of this suite are testing one server"
  end;

  (* ── Request/response plumbing ──────────────────────────────────────── *)
  let recv_chunk fd ~deadline =
    let remaining = deadline -. Unix.gettimeofday () in
    if remaining <= 0.0 then
      bail "timed out waiting for response bytes (server hung mid-response)";
    match Unix.select [ fd ] [] [] remaining with
    | [], _, _ ->
      bail (Printf.sprintf
        "no response bytes within the %.0fs deadline — server is not \
         answering (hung, or died between accept and respond)" remaining)
    | _ ->
      let b = Bytes.create 65536 in
      let n = try Unix.read fd b 0 65536 with Unix.Unix_error _ -> 0 in
      if n = 0 then
        bail "server closed the connection mid-response (no bytes left to \
              read but the response is incomplete) — a crashed or \
              prematurely-closing server, not a valid HTTP exchange"
      else Bytes.sub_string b 0 n
  in
  let recv_more fd pending ~deadline =
    pending := !pending ^ recv_chunk fd ~deadline
  in
  (* Parses exactly ONE response out of [pending], leaving any surplus bytes
     behind so pipelined responses can be read one after another. *)
  let read_response ?(head_only = false) fd pending ~deadline =
    let rec header_end () =
      match find_from !pending "\r\n\r\n" 0 with
      | Some i -> i
      | None -> recv_more fd pending ~deadline; header_end ()
    in
    let hend = header_end () in
    let head = String.sub !pending 0 hend in
    let status =
      if String.length head < 12 || not (String.starts_with ~prefix:"HTTP/1." head) then
        bail (Printf.sprintf "malformed status line: %S" head)
      else match int_of_string_opt (String.trim (String.sub head 9 3)) with
        | Some s -> s
        | None -> bail (Printf.sprintf "malformed status line: %S" head)
    in
    let lower = String.lowercase_ascii head in
    let clen =
      if head_only then 0
      else match find_from lower "\r\ncontent-length:" 0 with
      | None when status >= 100 && status < 200 -> 0
      | None ->
        bail (Printf.sprintf
          "response has no Content-Length header; this client cannot frame \
           the body:\n%S" head)
      | Some i ->
        let j = i + String.length "\r\ncontent-length:" in
        let k = match find_from head "\r\n" j with Some k -> k | None -> String.length head in
        (match int_of_string_opt (String.trim (String.sub head j (k - j))) with
         | Some n -> n
         | None -> bail (Printf.sprintf "unparsable Content-Length:\n%S" head))
    in
    let body_start = hend + 4 in
    (* Into a Buffer, not [pending ^ chunk]: that copies the whole body on
       every read, and reads can be small (8 KiB through a macOS socketpair),
       so a 16 MiB body could outlast its deadline while still arriving. *)
    let need = body_start + clen in
    if String.length !pending < need then begin
      let buf = Buffer.create need in
      Buffer.add_string buf !pending;
      while Buffer.length buf < need do
        Buffer.add_string buf (recv_chunk fd ~deadline)
      done;
      pending := Buffer.contents buf
    end;
    let body = String.sub !pending body_start clen in
    pending :=
      String.sub !pending (body_start + clen)
        (String.length !pending - body_start - clen);
    (status, body, lower)
  in
  let request_bytes ~meth ~path ~body ~keep_alive =
    Printf.sprintf
      "%s %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: %s\r\n\
       Content-Length: %d\r\n\r\n%s"
      meth path (if keep_alive then "keep-alive" else "close")
      (String.length body) body
  in
  let send fd s =
    let n = String.length s in
    let rec go off =
      if off < n then
        match Unix.write_substring fd s off (n - off) with
        | 0 -> bail "socket write returned 0 (server went away mid-request)"
        | w -> go (off + w)
        | exception Unix.Unix_error (e, _, _) ->
          bail (Printf.sprintf "socket write failed: %s (server went away \
                                mid-request)" (Unix.error_message e))
    in
    go 0
  in
  let connect_or_bail label =
    let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    match Unix.connect s (addr ()) with
    | () -> s
    | exception Unix.Unix_error (e, _, _) ->
      (try Unix.close s with _ -> ());
      bail (Printf.sprintf
        "could not connect to 127.0.0.1:%d for %s: %s — the server was \
         serving a moment ago, so it has since died or stopped accepting"
        !port label (Unix.error_message e))
  in
  let check_response label ~exp_status ~exp_body (status, body, _) =
    if status <> exp_status then
      bail (Printf.sprintf "%s: expected status %d, got %d (body was %S)"
              label exp_status status body);
    if body <> exp_body then
      bail (Printf.sprintf
        "%s: status %d was correct but the BODY was wrong — expected %S \
         (%d bytes), got %S (%d bytes).%s"
        label status exp_body (String.length exp_body) body (String.length body)
        (if body = "" then
           "  An empty body with a well-formed status is the exact signature \
            of the plug pipeline never running."
         else ""))
  in

  k { port = !port;
      bail;
      child_pid = (fun () -> !child);
      child_status;
      describe_status;
      connect_or_bail;
      send;
      request_bytes;
      read_response;
      check_response;
      read_log })

let check_head_response ctx label ~status ~length ((_, _, headers) as response) =
  ctx.check_response label ~exp_status:status ~exp_body:"" response;
  let prefix = "content-length:" in
  let lengths =
    String.split_on_char '\n' headers
    |> List.filter_map (fun line ->
      if String.starts_with ~prefix line then
        Some (String.trim (String.sub line (String.length prefix)
                (String.length line - String.length prefix)))
      else None)
  in
  Alcotest.(check (list string)) (label ^ " Content-Length")
    (Option.to_list length) lengths

let read_head_to_close ctx label path ~status ~length =
  let fd = ctx.connect_or_bail label in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    ctx.send fd (ctx.request_bytes ~meth:"HEAD" ~path ~body:"" ~keep_alive:false);
    let pending = ref "" in
    let deadline = Unix.gettimeofday () +. 10. in
    let ((_, _, headers) as response) = ctx.read_response ~head_only:true fd pending ~deadline in
    check_head_response ctx label ~status ~length response;
    Alcotest.(check string) (label ^ " buffered bytes after headers") "" !pending;
    let ready, _, _ = Unix.select [fd] [] [] (max 0. (deadline -. Unix.gettimeofday ())) in
    if ready = [] then ctx.bail (label ^ " connection did not close");
    Alcotest.(check int) (label ^ " bytes before EOF") 0 (Unix.read fd (Bytes.create 1) 0 1);
    headers)

let run_head_e2e ?(interpreted = false) ~variant ~slug ~evloop () =
  with_compiled_server ~interpreted ~variant ~slug ~evloop ~server_src (fun ctx ->
    let headers = read_head_to_close ctx "HEAD /" "/" ~status:200 ~length:None in
    Alcotest.(check bool) "HEAD preserves Content-Type" true
      (find_from headers "\r\ncontent-type: text/plain" 0 <> None);
    ignore (read_head_to_close ctx "HEAD /ping" "/ping" ~status:200 ~length:(Some "4"));
    ignore (read_head_to_close ctx "HEAD /missing" "/missing" ~status:404 ~length:None);
    if not interpreted then begin
      let fd = ctx.connect_or_bail "pipelined HEAD and GET" in
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
        let req meth path keep_alive = ctx.request_bytes ~meth ~path ~body:"" ~keep_alive in
        ctx.send fd (req "HEAD" "/ping" true ^ req "GET" "/ping" false);
        let pending = ref "" in
        let deadline = Unix.gettimeofday () +. 10. in
        check_head_response ctx "first pipelined response" ~status:200 ~length:(Some "4")
          (ctx.read_response ~head_only:true fd pending ~deadline);
        ctx.check_response "second pipelined response" ~exp_status:200 ~exp_body:"pong"
          (ctx.read_response fd pending ~deadline))
    end)

(* ── The original exercise: 65 requests, bodies, keep-alive, pipelining ── *)
(* Resident set size of [pid] in KiB via ps(1); identical flag on macOS and
   Linux. -1 if ps cannot answer (the assertion then fails loudly). *)
let rss_kib pid =
  let cmd = Printf.sprintf "ps -o rss= -p %d" pid in
  let ic = Unix.open_process_in cmd in
  let line = try input_line ic with End_of_file -> "" in
  ignore (Unix.close_process_in ic);
  match int_of_string_opt (String.trim line) with Some n -> n | None -> -1

let run_http_e2e ~variant ~slug ~evloop () =
  with_compiled_server ~variant ~slug ~evloop ~server_src (fun ctx ->
    let { bail; connect_or_bail; send; request_bytes; read_response;
          check_response; child_status; describe_status; child_pid; _ } = ctx in
    let req_timeout = 30.0 in
  (* ── Phase A: ~45 requests, each on its own connection ───────────────── *)
  (* One request per server process is what let a crash-on-request-2 ship.
     Cycling three routes means a constant responder cannot pass either. *)
  for i = 1 to 45 do
    let fd = connect_or_bail (Printf.sprintf "sequential request %d" i) in
    Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
      let pending = ref "" in
      let deadline = Unix.gettimeofday () +. req_timeout in
      let label = Printf.sprintf "sequential request %d/45" i in
      (* Request 1 is deliberately the 200-with-a-body route: a server whose
         plug pipeline never runs answers it `200 OK` with an empty body, so
         the FIRST thing this test reports is the body mismatch rather than a
         status mismatch on some other route. *)
      match i mod 3 with
      | 1 ->
        send fd (request_bytes ~meth:"GET" ~path:"/" ~body:"" ~keep_alive:false);
        check_response (label ^ " GET /") ~exp_status:200
          ~exp_body:"Hello from compiled March!"
          (read_response fd pending ~deadline)
      | 2 ->
        send fd (request_bytes ~meth:"GET" ~path:"/no/such/route" ~body:""
                   ~keep_alive:false);
        check_response (label ^ " GET /no/such/route") ~exp_status:404
          ~exp_body:"Not Found" (read_response fd pending ~deadline)
      | _ ->
        let payload = Printf.sprintf "echo-payload-%d" i in
        send fd (request_bytes ~meth:"POST" ~path:"/echo" ~body:payload
                   ~keep_alive:false);
        check_response (label ^ " POST /echo") ~exp_status:200
          ~exp_body:payload (read_response fd pending ~deadline))
  done;

  (* ── Phase B: keep-alive — 15 requests on ONE connection ─────────────── *)
  let ka_fd = connect_or_bail "keep-alive connection" in
  Fun.protect ~finally:(fun () -> try Unix.close ka_fd with _ -> ()) (fun () ->
    let pending = ref "" in
    for i = 1 to 15 do
      let deadline = Unix.gettimeofday () +. req_timeout in
      let payload = Printf.sprintf "keepalive-%d" i in
      send ka_fd (request_bytes ~meth:"POST" ~path:"/echo" ~body:payload
                    ~keep_alive:true);
      let (status, body, head) = read_response ka_fd pending ~deadline in
      check_response (Printf.sprintf "keep-alive request %d/15" i)
        ~exp_status:200 ~exp_body:payload (status, body, head);
      if find_from head "connection: close" 0 <> None then
        bail (Printf.sprintf
          "keep-alive request %d/15: server answered `Connection: close` \
           despite a keep-alive request — the connection is being torn down \
           per request" i)
    done);

  (* ── Phase C: HTTP pipelining — 5 requests written in one go ─────────── *)
  (* The most refcount-sensitive shape on the event-loop path: it batches a
     whole pipelined burst through the same pipeline closure in one loop. *)
  let pl_fd = connect_or_bail "pipelining connection" in
  Fun.protect ~finally:(fun () -> try Unix.close pl_fd with _ -> ()) (fun () ->
    let burst = Buffer.create 1024 in
    for i = 1 to 5 do
      Buffer.add_string burst
        (request_bytes ~meth:"POST" ~path:"/echo"
           ~body:(Printf.sprintf "pipelined-%d" i) ~keep_alive:true)
    done;
    send pl_fd (Buffer.contents burst);
    let pending = ref "" in
    let deadline = Unix.gettimeofday () +. req_timeout in
    for i = 1 to 5 do
      check_response (Printf.sprintf "pipelined response %d/5" i)
        ~exp_status:200 ~exp_body:(Printf.sprintf "pipelined-%d" i)
        (read_response pl_fd pending ~deadline)
    done);

  (* ── Phase C1: a long pipelined burst to a client that reads slowly ──── *)
  (* Regression guard. The event-loop server batches up to 32 pipelined
     responses into one writev; when a batch neared its iovec cap (~28
     responses) it wrote the batch early and IGNORED the result, so once the
     client's receive buffer was full (EAGAIN or a short write) those
     responses vanished and the connection carried on with the next ones.
     A small receive buffer and a pause before reading make the socket fill
     mid-batch; numbered bodies make a dropped or reordered response show. *)
  let slow_fd = connect_or_bail "slow-reader pipelining connection" in
  Fun.protect ~finally:(fun () -> try Unix.close slow_fd with _ -> ()) (fun () ->
    (try Unix.setsockopt_int slow_fd Unix.SO_RCVBUF 4096 with _ -> ());
    let n = 6000 in
    let burst = Buffer.create (n * 80) in
    for i = 1 to n do
      Buffer.add_string burst
        (request_bytes ~meth:"POST" ~path:"/echo"
           ~body:(Printf.sprintf "slow-%d" i) ~keep_alive:true)
    done;
    send slow_fd (Buffer.contents burst);
    Unix.sleepf 0.5;
    let pending = ref "" in
    let deadline = Unix.gettimeofday () +. req_timeout *. 4. in
    for i = 1 to n do
      check_response (Printf.sprintf "slow-reader pipelined response %d/%d" i n)
        ~exp_status:200 ~exp_body:(Printf.sprintf "slow-%d" i)
        (read_response slow_fd pending ~deadline)
    done);

  (* ── Phase C2: bodies larger than one read buffer ────────────────────── *)
  (* Regression guard. The event-loop server read into a FIXED 64 KB inline
     buffer. A body larger than that filled it, failed to parse, and returned
     IO_PARTIAL — and because the loop is edge-triggered, no further readable
     event was ever delivered for the bytes still sitting in the socket. The
     request was never dispatched: no response, no log line, connection hung
     until the peer gave up. Every upload over 64 KB was affected, which in
     practice meant every package publish to a registry.

     64 KB is the exact boundary, so probe either side of it and well past it.
     /echo returns the body verbatim, so a truncated or mis-assembled read
     shows up as a mismatch rather than merely a non-200. *)
  List.iter (fun size ->
    let fd = connect_or_bail (Printf.sprintf "large-body %d" size) in
    Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
      let pending = ref "" in
      let deadline = Unix.gettimeofday () +. req_timeout in
      (* Non-repeating payload: a run of one byte would hide an offset error. *)
      let payload = String.init size (fun i -> Char.chr (33 + (i mod 90))) in
      send fd (request_bytes ~meth:"POST" ~path:"/echo" ~body:payload
                 ~keep_alive:false);
      check_response
        (Printf.sprintf "%s POST /echo (%d-byte body)" variant size)
        ~exp_status:200 ~exp_body:payload (read_response fd pending ~deadline)))
    [ 32 * 1024; 64 * 1024; 65536 + 1; 256 * 1024; 1024 * 1024 ];

  (* ── Phase E: no per-request leak ────────────────────────────────────── *)
  (* The runtime read the handler's result Conn (status/headers/body) and
     wrote the response, but never released it — neither server did — so
     every request leaked the result record plus the strings and header
     cells it owns (~0.46 KiB measured with MARCH_TRACE_GC; forgepm at 800
     req/s grew 400 MB/min).

     The PRIMARY check is the runtime's exact live-object gauge
     (march_live_allocs: +1 per heap alloc, -1 per free-on-rc-zero), read
     through the server's own GET /live route between windows.  It does not
     move with allocator behaviour, machine load or core count, so it can be
     a near-zero bound: a leak of even one object per request moves it by
     20,000.

     The SECONDARY check is RSS, kept for leaks the gauge cannot see (a raw
     C malloc per request in the HTTP runtime), and it is a SLOPE, not a
     single before/after delta.  A single delta was flaky (see
     specs/progress/2026-10-03-http-evloop-rss-flake.md): in about 1 run in
     10 the event-loop server's post-warm-up RSS reading comes in ~2.3 MiB
     LOW and the first window "grows" back to the usual plateau (measured
     64-420 KiB in 18/20 runs, 2248/2336/2504 KiB in the rest, while the
     gauge stayed at +0 and every later window grew 0 KiB).  That step
     happens once; a leak grows every window.  So RSS fails only when EVERY
     window grows past the bound. *)
  let pid = match child_pid () with Some p -> p | None -> bail "server pid unknown" in
  let burst = 50 and window_rounds = 100 and windows = 4 in
  let pipelined_rounds n =
    for _ = 1 to n do
      let fd = connect_or_bail "leak-check connection" in
      Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
        let b = Buffer.create 4096 in
        for _ = 1 to burst do
          Buffer.add_string b
            (request_bytes ~meth:"GET" ~path:"/ping" ~body:"" ~keep_alive:true)
        done;
        send fd (Buffer.contents b);
        let pending = ref "" in
        let deadline = Unix.gettimeofday () +. req_timeout in
        for _ = 1 to burst do
          let (status, body, _) = read_response fd pending ~deadline in
          if status <> 200 || body <> "pong" then
            bail (Printf.sprintf "leak-check: expected 200 pong, got %d %S" status body)
        done)
    done
  in
  (* The gauge, read through GET /live on a fresh connection.  The value
     includes the /live request's own in-flight objects, identical on every
     read; read twice and keep the second so a first-use allocation (seen as
     a +2 between the first and second read) is not counted as growth. *)
  let live_once () =
    let fd = connect_or_bail "live-objects probe" in
    Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
      let pending = ref "" in
      let deadline = Unix.gettimeofday () +. req_timeout in
      send fd (request_bytes ~meth:"GET" ~path:"/live" ~body:"" ~keep_alive:false);
      let (status, body, _) = read_response fd pending ~deadline in
      match status, int_of_string_opt (String.trim body) with
      | 200, Some n -> n
      | _ -> bail (Printf.sprintf "live-objects probe: expected 200 <int>, got %d %S"
                     status body))
  in
  let live () = ignore (live_once ()); live_once () in
  let rss () =
    match rss_kib pid with
    | n when n >= 0 -> n
    | _ -> bail "could not read server RSS"
  in
  (* Warm-up: buffers, caches, and on Linux the allocator's heap, which
     settles in one step of ~2-3.5 MB somewhere in the first few thousand
     requests (CI's event-loop leg failed at 3024-3580 KiB when 1,000
     requests left that step inside the measured window).  The per-window
     RSS rule above tolerates the step wherever it lands; warming past it
     keeps the reported marks flat. *)
  pipelined_rounds 200;
  let live_before = live () in
  let rss_marks = ref [ rss () ] in
  for _ = 1 to windows do
    pipelined_rounds window_rounds;
    rss_marks := rss () :: !rss_marks
  done;
  let live_after = live () in
  let rss_marks = List.rev !rss_marks in
  let requests = burst * window_rounds * windows in
  let rec deltas = function a :: (b :: _ as t) -> (b - a) :: deltas t | _ -> [] in
  let window_growth = deltas rss_marks in
  let live_growth = live_after - live_before in
  Printf.eprintf "[http e2e %s] live objects before=%d after=%d (%+d) over %d requests; \
                  rss marks KiB [%s], per-window growth [%s]\n%!"
    variant live_before live_after live_growth requests
    (String.concat "; " (List.map string_of_int rss_marks))
    (String.concat "; " (List.map string_of_int window_growth));
  (* Slack for objects still held by a connection the server has not yet
     seen close when /live is answered; a one-object-per-request leak is
     40x this. *)
  if live_growth > 500 then
    bail (Printf.sprintf
      "live March objects grew by %d over %d requests (before %d, after %d): \
       a per-request object leak; the handler's result Conn is not being \
       released per request" live_growth requests live_before live_after);
  (* 256 KiB per 5,000-request window is ~52 bytes per request.  Steady
     state after warm-up measured 0-8 KiB per window on both servers. *)
  if List.for_all (fun g -> g > 256) window_growth then
    bail (Printf.sprintf
      "server RSS grew in every window over %d requests (KiB per 5000-request \
       window: %s): a per-request native-memory leak in the HTTP runtime"
      requests (String.concat ", " (List.map string_of_int window_growth)));

  (* ── Phase D: still serving, and still ALIVE ─────────────────────────── *)
  let fd = connect_or_bail "final request" in
  Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
    let pending = ref "" in
    let deadline = Unix.gettimeofday () +. req_timeout in
    send fd (request_bytes ~meth:"GET" ~path:"/ping" ~body:"" ~keep_alive:false);
    check_response "final GET /ping" ~exp_status:200 ~exp_body:"pong"
      (read_response fd pending ~deadline));

  (* The segfault that shipped was completely silent — nothing on stderr, the
     process just vanished.  Assert the process explicitly, and report how it
     died rather than merely "requests stopped working". *)
  (match child_status () with
   | `Alive -> ()
   | st ->
     bail (Printf.sprintf
       "server process is NOT alive after serving the request sequence: it %s. \
        A server that dies after serving requests is a crash, never a skip."
       (describe_status st)))
  )

(* ── Pooled actor exercise ──────────────────────────────────────────────── *)
(* A depot-shaped actor Pool driven from HTTP handler pthreads through
   task_spawn(actor_call): the path forgepm's Repo would take with depot's
   Pool. Four assertions a connect-per-query server cannot fake:
     1. sequential correctness (body names a pooled conn + intact 64 KiB buf)
     2. 32-way concurrent burst: every response 200, none hung
     3. /stats out=0 afterwards: every checkout was checked back in
     4. server RSS grew < 8 MiB across the burst (a per-request conn leak
        would be 1600 x 64 KiB ~ 100 MiB)
     5. /reclaim: the dead procs of the checkout tasks are freed (none was,
        ~550 bytes a request, while listen pinned the reclaim epoch; too
        small for the RSS bound in 4 to see)
   plus the process is still alive. *)

let pooled_server_src () =
  let path =
    Filename.concat (march_project_root ()) "test/native/pooled_actor_http.march" in
  let ic = open_in_bin path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic; s

let conn_body_ok body =
  (* conn=<1..64>:65536 — the fixture pools 64 conns (>= the 32-way burst) *)
  match String.index_opt body ':' with
  | None -> false
  | Some i ->
    String.length body > 5
    && String.sub body 0 5 = "conn="
    && (match int_of_string_opt (String.sub body 5 (i - 5)) with
        | Some id -> id >= 1 && id <= 64
        | None -> false)
    && String.sub body i (String.length body - i) = ":65536"

let run_pooled_e2e ?extra_env ~variant ~slug ~evloop () =
  with_compiled_server ?extra_env ~variant ~slug ~evloop ~server_src:(pooled_server_src ())
    (fun ctx ->
    let { bail; connect_or_bail; send; request_bytes; read_response;
          child_status; describe_status; child_pid; _ } = ctx in
    let req_timeout = 30.0 in
    let get path =
      let fd = connect_or_bail ("GET " ^ path) in
      Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
        let pending = ref "" in
        let deadline = Unix.gettimeofday () +. req_timeout in
        send fd (request_bytes ~meth:"GET" ~path ~body:"" ~keep_alive:false);
        let (status, body, _) = read_response fd pending ~deadline in
        (status, body))
    in
    let pid () = match child_pid () with Some p -> p | None -> bail "server pid unknown" in

    (* 1. sequential *)
    for i = 1 to 200 do
      let (st, body) = get "/" in
      if st <> 200 || not (conn_body_ok body) then
        bail (Printf.sprintf "sequential request %d/200: expected 200 conn=<1..64>:65536, got %d %S" i st body)
    done;

    (* 2. concurrent burst: 32 threads x 50 requests. Threads record their
       first failure instead of calling bail (Alcotest.fail from a non-main
       thread is not reliable). *)
    let burst label =
      let failures = Mutex.create () in
      let first_failure = ref None in
      let note_failure msg =
        Mutex.lock failures;
        (if !first_failure = None then first_failure := Some msg);
        Mutex.unlock failures
      in
      let worker t () =
        try
          for i = 1 to 50 do
            let (st, body) = get "/" in
            if st <> 200 || not (conn_body_ok body) then
              note_failure (Printf.sprintf "thread %d request %d/50: got %d %S" t i st body)
          done
        with e -> note_failure (Printf.sprintf "thread %d raised %s" t (Printexc.to_string e))
      in
      let threads = List.init 32 (fun t -> Thread.create (worker t) ()) in
      List.iter Thread.join threads;
      (match !first_failure with
       | Some msg -> bail (label ^ ": " ^ msg)
       | None -> ())
    in

    (* 3. no leaked checkouts. Checkin is an async send; allow it to land. *)
    let rec stats_zero tries =
      let (st, body) = get "/stats" in
      if st = 200 && body = "out=0" then ()
      else if tries = 0 then
        bail (Printf.sprintf "/stats after burst: expected 200 out=0, got %d %S (checkouts never checked back in)" st body)
      else (Unix.sleepf 0.1; stats_zero (tries - 1))
    in

    (* 5. dead procs freed. Every checkout runs a task, and every one must be
       reclaimed. Reclamation runs behind a grace period, which a loaded CI
       machine with one scheduler can stretch to seconds, so allow up to 30 s.
       Wait for all of them before measuring RSS: each unreclaimed task still
       holds its stack (64 KiB), and measuring at freed=1000 once read ~800
       pending stacks (~50 MB) as a leak on Linux CI. *)
    let read_freed () =
      let (st, body) = get "/reclaim" in
      let n = if st = 200 && String.length body > 6 && String.sub body 0 6 = "freed="
        then int_of_string_opt (String.sub body 6 (String.length body - 6)) else None in
      (st, body, n)
    in
    let freed_all want =
      let rec go tries =
        match read_freed () with
        | (_, _, Some n) when n >= want -> n
        | (st, body, _) when tries = 0 ->
          bail (Printf.sprintf "/reclaim after %d pooled requests: expected freed >= %d within 30 s, got %d %S (dead procs are never freed: a blocked scheduler thread pins the reclaim epoch)" want want st body)
        | _ -> Unix.sleepf 0.1; go (tries - 1)
      in
      go 300
    in

    (* 4. RSS flat. One measured burst cannot tell a per-request leak from
       one-time growth, and on Linux the thread-pool server keeps growing
       once in a way no single warm-up reliably exhausts. The pool starts a
       worker whenever every worker is busy (pool_grow_if_starved), so its
       size is the highest concurrency any burst has reached so far, and that
       peak is a race between 32 clients: on a loaded runner a later burst
       can out-peak the warm-up and start more workers. Each new worker brings
       its own mimalloc thread heap and stack, ~2 MB resident on Linux, which
       stays resident while the worker idles. Reproduced on linux/arm64 with
       the same mimalloc build: one measured burst went from 35 to 40 threads
       and RSS rose 10.8 MB, the size of the 10.9 MB failure on ubuntu CI.
       That growth is bounded (the pool never shrinks, so it can only happen
       until the peak is reached); a per-request leak instead adds the same
       amount to EVERY burst.

       So: one unmeasured warm-up, then [measured_bursts] equal bursts, with
       RSS settled after each. A burst's growth is credited [per_thread_kib]
       for each thread the server gained during it (only where /proc gives a
       thread count; elsewhere nothing is credited), and the credited growth
       must average at most [bound_kib] per burst. The credit is ~1.4x the
       measured per-worker cost: generous enough that pool growth never
       reads as a leak, small enough that an 8 KiB-per-request leak still
       fails when the pool grows in the same bursts (checked: its credited
       total stays well over the bound). The sensitivity is the old
       single-burst check's (8 MiB per 1600 requests, ~5 KiB per request),
       averaged over three bursts instead of read off one. *)
    let bound_kib = 8 * 1024 in
    let per_thread_kib = 3 * 1024 in
    let measured_bursts = 3 in
    let requests_per_burst = 32 * 50 in
    (* Threads in the server; -1 where /proc is absent (macOS). *)
    let threads_of pid =
      try
        let ic = open_in (Printf.sprintf "/proc/%d/status" pid) in
        Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
          let rec go () =
            let line = input_line ic in
            if String.length line > 8 && String.sub line 0 8 = "Threads:" then
              int_of_string (String.trim (String.sub line 8 (String.length line - 8)))
            else go ()
          in
          go ())
      with _ -> -1
    in
    (* Each burst ends with every checkout back in the pool and every task
       reclaimed, then gives RSS up to 5 s to settle (freed stacks go back to
       the OS a little after reclamation). *)
    let finish_burst ~freed_want ~prev_rss ~prev_threads =
      stats_zero 20;
      let freed = freed_all freed_want in
      let threads = threads_of (pid ()) in
      let credit_kib =
        if threads < 0 || prev_threads < 0 then 0
        else per_thread_kib * max 0 (threads - prev_threads) in
      let rec settled_rss tries =
        let rss = rss_kib (pid ()) in
        if rss < 0 || prev_rss < 0 || rss - prev_rss - credit_kib <= bound_kib || tries = 0 then rss
        else (Unix.sleepf 0.25; settled_rss (tries - 1))
      in
      let rss = settled_rss 20 in
      if rss < 0 then bail "could not read server RSS";
      (freed, rss, threads, credit_kib)
    in

    (* Warm-up burst, unmeasured: absorbs most of the one-time growth. *)
    burst "warm-up burst";
    let freed_want = ref (200 + requests_per_burst) in
    let (_, rss0, threads0, _) =
      finish_burst ~freed_want:!freed_want ~prev_rss:(-1) ~prev_threads:(-1) in
    Printf.eprintf "[pooled e2e %s] after warm-up: rss=%d KiB threads=%d\n%!"
      variant rss0 threads0;

    let rec measure i prev_rss prev_threads acc =
      if i > measured_bursts then List.rev acc
      else begin
        burst (Printf.sprintf "measured burst %d/%d" i measured_bursts);
        freed_want := !freed_want + requests_per_burst;
        let (freed, rss, threads, credit) =
          finish_burst ~freed_want:!freed_want ~prev_rss ~prev_threads in
        let growth = rss - prev_rss in
        Printf.eprintf "[pooled e2e %s] burst %d/%d: rss=%d KiB growth=%d KiB threads=%d (credit %d KiB) freed=%d\n%!"
          variant i measured_bursts rss growth threads credit freed;
        measure (i + 1) rss threads ((growth, growth - credit) :: acc)
      end
    in
    let growths = measure 1 rss0 threads0 [] in
    let net_kib = List.fold_left (fun acc (_, n) -> acc + n) 0 growths in
    let net_bound_kib = measured_bursts * bound_kib in
    if net_kib > net_bound_kib then
      bail (Printf.sprintf "server RSS grew %d KiB over %d bursts of %d pooled requests after crediting %d KiB per new server thread (growth per burst: %s KiB; bound %d): a per-request leak of the pooled conn or its reply"
              net_kib measured_bursts requests_per_burst per_thread_kib
              (String.concat ", " (List.map (fun (g, _) -> string_of_int g) growths))
              net_bound_kib);

    (* alive *)
    (match child_status () with
     | `Alive -> ()
     | st -> bail (Printf.sprintf "server process is NOT alive after the pooled exercise: it %s" (describe_status st))))


(* ── Graceful stop with a keep-alive connection open ───────────────────────
   SIGTERM stops the accept loop and then joins every worker thread, and a
   worker serving a keep-alive connection sat in its idle wait (60s) -- or,
   for a client whose requests kept resetting that clock, forever -- so
   `systemctl restart` of a server with any open connection stalled for the
   unit's whole stop timeout and ended in SIGKILL (forgepm, December 2026:
   91s, answered requests the whole time).  `Idle` holds one connection open
   after a request; `Busy` keeps sending requests on one connection across
   the SIGTERM and must be told `Connection: close`. *)
let run_graceful_stop_e2e ~variant ~slug ~evloop ~mode () =
  with_compiled_server ~variant ~slug ~evloop ~server_src (fun ctx ->
    let { bail; connect_or_bail; send; request_bytes; read_response;
          check_response; child_pid; child_status; describe_status; _ } = ctx in
    let timeout () = Unix.gettimeofday () +. 30.0 in
    let pid = match child_pid () with
      | Some p -> p | None -> bail "no server pid" in
    let fd = connect_or_bail "keep-alive connection" in
    Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
      let pending = ref "" in
      let ping label =
        send fd (request_bytes ~meth:"GET" ~path:"/ping" ~body:"" ~keep_alive:true);
        let ((_, _, head) as r) = read_response fd pending ~deadline:(timeout ()) in
        check_response label ~exp_status:200 ~exp_body:"pong" r;
        head
      in
      ignore (ping "request before the stop");
      (match mode with
       | `Idle -> Unix.kill pid Sys.sigterm
       | `Busy ->
         Unix.kill pid Sys.sigterm;
         (* The signal handler runs asynchronously; keep asking until the
            server says it is closing.  500 requests is far more than the
            handler needs. *)
         let rec until_close i =
           if i > 500 then
             bail "500 requests after SIGTERM and the server never answered \
                   `Connection: close`: a busy keep-alive client holds the \
                   stop open indefinitely"
           else
             let head = ping (Printf.sprintf "request %d after SIGTERM" i) in
             if find_from head "connection: close" 0 = None then until_close (i + 1)
         in
         until_close 1);
      let t0 = Unix.gettimeofday () in
      let rec wait () =
        match child_status () with
        | `Alive ->
          if Unix.gettimeofday () -. t0 > 10.0 then
            bail "server still running 10s after SIGTERM with a keep-alive \
                  connection open: the stop waits on the connection (the idle \
                  timeout is 60s; steady traffic never lets it expire)"
          else (Unix.sleepf 0.05; wait ())
        | `Exited 0 -> ()
        | st -> bail (Printf.sprintf "server did not stop cleanly after SIGTERM: %s"
                        (describe_status st))
      in
      wait ()))

(* ── Request size cap (HttpServer.max_request_bytes) ──────────────────────
   Every request on every route used to be buffered up to a hard-coded 32 MiB
   before any plug (auth included) ran, so a few dozen concurrent anonymous
   uploads could exhaust a memory-limited server (forgepm, December 2026:
   ~22 x 32 MiB past a 700 MB MemoryMax). The cap is now configurable and is
   enforced as soon as the headers arrive: an over-cap Content-Length is
   answered 413 WITHOUT the body being sent at all here, which is what proves
   the server did not wait to buffer it. *)

(** A server whose only interesting route reports the body's byte count (so a
    32 MiB body is not echoed back). [cap] is spliced in as
    [HttpServer.max_request_bytes(cap)]; [None] keeps the default. *)
let size_cap_server_src cap =
  Printf.sprintf {|mod HttpSizeCapE2e do

  needs IO.Process
  needs IO.NetListen

  fn router(conn) do
    match (HttpServer.method(conn), HttpServer.path_info(conn)) do
    (:get, Cons("ping", Nil)) -> conn |> HttpServer.text(200, "pong")
    (:post, Cons("len", Nil)) ->
      conn |> HttpServer.text(200, int_to_string(String.byte_size(HttpServer.req_body(conn))))
    _ -> conn |> HttpServer.text(404, "Not Found")
    end
  end

  fn port_from_env() do
    match Authority.must(Process.env("MARCH_TEST_HTTP_PORT")) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn main() needs IO.NetListen, IO.Process do
    let port = port_from_env()
    if port == 0 do
      Authority.ignore(Process.exit(2))
    else
      Authority.must(HttpServer.new(port)
      %s|> HttpServer.plug(router)
      |> HttpServer.listen())
    end
  end

end
|}
    (match cap with
     | None -> ""
     | Some n -> Printf.sprintf "|> HttpServer.max_request_bytes(%d)\n      " n)

(** The head of a POST /len whose WHOLE request (head + body) is [total]
    bytes; returns (head, body length). *)
let sized_head total =
  let head_for clen =
    Printf.sprintf
      "POST /len HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\
       Content-Length: %d\r\n\r\n" clen in
  (* The head's length depends on the digits of clen; settle it. *)
  let rec fix clen =
    let h = head_for clen in
    let c' = total - String.length h in
    if c' = clen then (h, clen) else fix c' in
  fix (total - String.length (head_for total))

let run_size_cap_e2e ~variant ~slug ~evloop ?(extra_env = [||]) ~cap ~effective () =
  with_compiled_server ~extra_env ~variant ~slug ~evloop
    ~server_src:(size_cap_server_src cap) (fun ctx ->
    let { bail; connect_or_bail; send; read_response; check_response;
          child_status; describe_status; _ } = ctx in
    let timeout () = Unix.gettimeofday () +. 30.0 in
    let with_conn label f =
      let fd = connect_or_bail label in
      Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () -> f fd) in
    (* Over the cap by its Content-Length: send ONLY the head and expect the
       413 back. A server that waited to buffer the body would answer nothing
       (the client sends no more) and this read would time out. Then EOF. *)
    let expect_413_from_head label total =
      with_conn label (fun fd ->
        let (head, _) = sized_head total in
        send fd head;
        let pending = ref "" in
        let (st, body, _) = read_response fd pending ~deadline:(timeout ()) in
        if st <> 413 then
          bail (Printf.sprintf "%s: expected 413 for a %d-byte request (cap %d) from \
                                its headers alone, got %d %S" label total effective st body);
        (match Unix.select [ fd ] [] [] 10.0 with
         | [], _, _ -> bail (label ^ ": the connection stayed open after the 413")
         | _ ->
           let b = Bytes.create 16 in
           let n = try Unix.read fd b 0 16 with Unix.Unix_error _ -> 0 in
           if n <> 0 then bail (label ^ ": bytes after the 413; expected the close")))
    in
    (* Exactly at the cap: served, and the whole body arrived. *)
    let expect_served label total =
      with_conn label (fun fd ->
        let (head, clen) = sized_head total in
        let body = String.make clen 'x' in
        send fd (head ^ body);
        let pending = ref "" in
        check_response (Printf.sprintf "%s (%d-byte request, cap %d)" label total effective)
          ~exp_status:200 ~exp_body:(string_of_int clen)
          (read_response fd pending ~deadline:(timeout ())))
    in
    expect_served "request exactly at the cap" effective;
    expect_413_from_head "one byte over the cap" (effective + 1);
    expect_413_from_head "Content-Length far past the cap" (effective * 64);
    (* No Content-Length: a header section that never ends. Exactly [cap]
       bytes, so the server reads all of it (no unread bytes, no RST eating
       the response) and refuses it on the bytes it actually holds. *)
    if effective <= 4 * 1024 * 1024 then
      with_conn "headers alone filling the cap" (fun fd ->
        let start = "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: " in
        send fd (start ^ String.make (effective - String.length start) 'p');
        let pending = ref "" in
        let (st, body, _) = read_response fd pending ~deadline:(timeout ()) in
        if st <> 413 then
          bail (Printf.sprintf "an unterminated %d-byte header section (cap %d): \
                                expected 413, got %d %S" effective effective st body));
    (* Still serving. *)
    with_conn "ping after the refusals" (fun fd ->
      send fd "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
      let pending = ref "" in
      check_response "GET /ping after the refusals" ~exp_status:200 ~exp_body:"pong"
        (read_response fd pending ~deadline:(timeout ())));
    match child_status () with
    | `Alive -> ()
    | st -> bail (Printf.sprintf "server is NOT alive after the size-cap exercise: it %s"
                    (describe_status st)))

(* ── A handler that panics ───────────────────────────────────────────────
   A panic in a request handler used to exit the whole compiled server (the
   interpreter's server already answered 500): one bad request dropped every
   other connection.  march_http_call_pipeline now runs the pipeline under a
   catcher, so the request gets a 500, its connection is closed, and the
   server goes on.  Each panic is logged on stderr. *)
let panic_server_src = {|mod HttpPanicE2e do

  needs IO.Process
  needs IO.NetListen

  fn router(conn) do
    match HttpServer.path_info(conn) do
    Cons("ping", Nil) -> conn |> HttpServer.text(200, "pong")
    Cons("boom", Nil) -> do
      let _ = panic("handler exploded")
      conn |> HttpServer.text(200, "unreachable")
    end
    Cons("div", Nil) -> do
      let z = String.byte_size(HttpServer.path(conn)) - 4
      conn |> HttpServer.text(200, int_to_string(10 / z))
    end
    _ -> conn |> HttpServer.text(404, "Not Found")
    end
  end

  fn port_from_env() do
    match Authority.must(Process.env("MARCH_TEST_HTTP_PORT")) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn main() needs IO.NetListen, IO.Process do
    let port = port_from_env()
    if port == 0 do
      Authority.ignore(Process.exit(2))
    else
      Authority.must(HttpServer.new(port)
      |> HttpServer.plug(router)
      |> HttpServer.listen())
    end
  end

end
|}

let run_panic_e2e ?(interpreted = false) ~variant ~slug ~evloop () =
  with_compiled_server ~interpreted ~variant ~slug ~evloop ~server_src:panic_server_src
    (fun ctx ->
    let { bail; connect_or_bail; send; read_response; check_response;
          child_status; describe_status; _ } = ctx in
    let timeout () = Unix.gettimeofday () +. 30.0 in
    let request label path ~exp_status ~exp_body =
      let fd = connect_or_bail label in
      Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
        send fd (Printf.sprintf
          "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n" path);
        let pending = ref "" in
        check_response label ~exp_status ~exp_body
          (read_response fd pending ~deadline:(timeout ())))
    in
    request "GET /ping before" "/ping" ~exp_status:200 ~exp_body:"pong";
    ignore (read_head_to_close ctx "panicking HEAD /boom" "/boom" ~status:500 ~length:None);
    for i = 1 to 20 do
      let path = if i mod 2 = 0 then "/boom" else "/div" in
      request (Printf.sprintf "panicking GET %s #%d" path i) path
        ~exp_status:500 ~exp_body:"Internal Server Error";
      (match child_status () with
       | `Alive -> ()
       | st -> bail (Printf.sprintf "server died on panicking request #%d (%s): it %s"
                       i path (describe_status st)))
    done;
    (* A keep-alive connection whose second request panics: the first is
       answered, the panic closes the connection.  (The interpreter's server
       closes every connection after one response, so not there.) *)
    if not interpreted then begin
    let fd = connect_or_bail "keep-alive then panic" in
    Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
      send fd "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
      let pending = ref "" in
      check_response "keep-alive GET /ping" ~exp_status:200 ~exp_body:"pong"
        (read_response fd pending ~deadline:(timeout ()));
      send fd "GET /boom HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
      check_response "keep-alive GET /boom" ~exp_status:500
        ~exp_body:"Internal Server Error"
        (read_response fd pending ~deadline:(timeout ())))
    end;
    request "GET /ping after the panics" "/ping" ~exp_status:200 ~exp_body:"pong";
    match child_status () with
    | `Alive -> ()
    | st -> bail (Printf.sprintf "server is NOT alive after the panics: it %s"
                    (describe_status st)))

(* ── HttpServer.spawn_n: serve n requests, release each result, then exit ── *)

(** The March program is the client here: it forks a [spawn_n] server for 8
    requests, sends 8 GETs whose bodies are the child's [live_allocs()],
    waits for the child, and prints "stopped".  Three todos in one test:
    the child used to signal "ready" before binding, the compiled child never
    stopped (so [wait_for] hung), and it passed no releaser, so every
    request leaked its result (live allocations grew by 12 a request). *)
let spawn_n_src = {|mod SpawnNE2e do
  needs IO.Console, IO.NetListen, IO.NetConnect, IO.Process

  fn body_of(r) do
    match r do
      Ok(resp) -> Http.response_body(resp)
      Err(_) -> "error"
    end
  end

  fn port_from_env() do
    match Authority.must(Process.env("MARCH_TEST_HTTP_PORT")) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 18431
      end
    None -> 18431
    end
  end

  fn ask(c, url, i, n) do
    if i > n do ()
    else
      println("live " ++ body_of(HttpClient.get(c, url)))
      ask(c, url, i + 1, n)
    end
  end

  fn main() do
    let port = port_from_env()
    let server = HttpServer.new(port)
      |> HttpServer.plug(fn conn -> HttpServer.text(conn, 200, int_to_string(live_allocs())))
    match HttpServer.spawn_n(server, 8) do
      Err(_) -> println("spawn_n refused")
      Ok(h) ->
        if h < 0 do println("spawn_n could not bind")
        else
          ask(HttpClient.new_client(), "http://127.0.0.1:" ++ int_to_string(port) ++ "/", 1, 8)
          HttpServer.wait_for(h)
          println("stopped")
        end
    end
  end
end
|}

let run_spawn_n_e2e ~variant ~slug ~evloop ?(interpreted = false) () =
  let main_exe = find_main_exe () in
  let root = march_project_root () in
  let tmp = Filename.temp_file ("march_spawn_n_" ^ slug) "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o755;
  let src = Filename.concat tmp "spawn_n.march" in
  let oc = open_out src in
  output_string oc spawn_n_src;
  close_out oc;
  let bin = Filename.concat tmp "spawn_n" in
  let compiled =
    if interpreted then Some main_exe
    else compile_march_or_skip ~cmd_prefix:(Printf.sprintf "cd %s &&" (Filename.quote root))
        ~extra_args:"--opt 2" ~main_exe ~bin ~src () in
  match compiled with
  | None -> ()
  | Some exe ->
    let out = Filename.concat tmp "out.txt" in
    let port = pick_free_port () in
    let argv = Array.append
        [| "env"; (if evloop then "MARCH_HTTP_EVLOOP=1" else "MARCH_HTTP_EVLOOP=0");
           Printf.sprintf "MARCH_TEST_HTTP_PORT=%d" port; exe |]
        (if interpreted then [| src |] else [||]) in
    let st = run_with_timeout ~timeout_secs:60.0 ~stdout_file:out argv in
    let text = try In_channel.with_open_bin out In_channel.input_all with _ -> "" in
    let fail msg = Alcotest.failf "[spawn_n: %s] %s\n--- output ---\n%s" variant msg text in
    (match st with
     | `Timeout -> fail "timed out: the spawn_n child did not stop after 8 requests"
     | `Exited 0 -> ()
     | `Exited rc -> fail (Printf.sprintf "exited with status %d" rc));
    let lines = String.split_on_char '\n' (String.trim text) in
    let lives = List.filter_map (fun l ->
        match String.split_on_char ' ' l with
        | [ "live"; n ] -> Some n | _ -> None) lines in
    if List.length lives <> 8 then fail "expected 8 answered requests";
    if List.nth lines (List.length lines - 1) <> "stopped" then
      fail "expected \"stopped\" after wait_for";
    (* The interpreter has no RC, so its live count means nothing. *)
    if not interpreted then begin
      let n i = int_of_string_opt (List.nth lives i) in
      match n 1, n 7 with
      | Some a, Some b when b <= a -> ()
      | _ -> fail "live allocations grew between request 2 and request 8: \
                   the handler results leak"
    end

(* ── WebSocket: a fragmented message is reassembled ─────────────────────── *)

let ws_fragment_server_src = {|mod WsFragE2e do
  needs IO.Process
  needs IO.NetListen
  needs IO.WebSocket

  fn ws_loop(sock) do
    match WebSocket.recv(sock) do
    TextFrame(m) ->
      WebSocket.send_frame(sock, TextFrame(m))
      ws_loop(sock)
    BinaryFrame(m) ->
      WebSocket.send_frame(sock, TextFrame("binary:" ++ m))
      ws_loop(sock)
    Close(code, reason) ->
      WebSocket.send_frame(sock, TextFrame("close:" ++ int_to_string(code) ++ ":" ++ reason))
    _ -> ws_loop(sock)
    end
  end

  fn router(conn) do
    if HttpServer.path(conn) == "/ws" do
      WebSocket.upgrade(conn, fn s -> ws_loop(s))
    else
      conn |> HttpServer.text(200, "pong")
    end
  end

  fn port_from_env() do
    match Authority.must(Process.env("MARCH_TEST_HTTP_PORT")) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn main() needs IO.NetListen, IO.Process, IO.WebSocket do
    Authority.must(HttpServer.new(port_from_env())
    |> HttpServer.plug(router)
    |> HttpServer.listen())
  end
end
|}

(** One client frame, masked with a non-zero key (as every client must). *)
let ws_client_frame ~fin ~opcode payload =
  let n = String.length payload in
  assert (n < 126);
  let mask = "\x37\xfa\x21\x3d" in
  let b = Buffer.create (n + 6) in
  Buffer.add_char b (Char.chr ((if fin then 0x80 else 0) lor opcode));
  Buffer.add_char b (Char.chr (0x80 lor n));
  Buffer.add_string b mask;
  String.iteri (fun i c ->
      Buffer.add_char b (Char.chr (Char.code c lxor Char.code mask.[i land 3]))) payload;
  Buffer.contents b

(** RFC 6455 5.4: a text message sent as three frames (FIN clear, then
    continuation frames, opcode 0) with a Ping between them must reach the
    handler as ONE TextFrame.  The reader used to treat opcode 0 as unknown
    and answer Close(1002, "unknown opcode").  A binary message is checked
    the same way, then a continuation with no message open is a 1002. *)
let run_ws_fragment_e2e ?(interpreted = false) ~variant ~slug ~evloop () =
  with_compiled_server ~interpreted ~variant ~slug ~evloop
    ~server_src:ws_fragment_server_src (fun ctx ->
    let { bail; connect_or_bail; send; _ } = ctx in
    let fd = connect_or_bail "WebSocket upgrade" in
    Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
      send fd "GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n\
               Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
               Sec-WebSocket-Version: 13\r\n\r\n";
      let pending = Buffer.create 256 in
      let deadline () = Unix.gettimeofday () +. 30.0 in
      let fill dl =
        let remaining = dl -. Unix.gettimeofday () in
        if remaining <= 0.0 then bail "timed out waiting for the server";
        match Unix.select [ fd ] [] [] remaining with
        | [], _, _ -> bail "timed out waiting for the server"
        | _ ->
          let chunk = Bytes.create 4096 in
          let n = try Unix.read fd chunk 0 4096 with _ -> 0 in
          if n = 0 then bail
              (Printf.sprintf "connection closed; got so far: %S" (Buffer.contents pending));
          Buffer.add_subbytes pending chunk 0 n
      in
      let take k =
        let s = Buffer.contents pending in
        Buffer.clear pending;
        Buffer.add_string pending (String.sub s k (String.length s - k));
        String.sub s 0 k
      in
      (* the 101 response *)
      let dl = deadline () in
      let rec handshake () =
        match find_from (Buffer.contents pending) "\r\n\r\n" 0 with
        | Some i -> let h = take (i + 4) in
          if String.length h < 12 || String.sub h 0 12 <> "HTTP/1.1 101" then
            bail (Printf.sprintf "upgrade refused: %S" h)
        | None -> fill dl; handshake ()
      in
      handshake ();
      (* one unmasked server text frame *)
      let read_text label =
        let dl = deadline () in
        while Buffer.length pending < 2 do fill dl done;
        let h = Buffer.contents pending in
        let n = Char.code h.[1] land 0x7F in
        if n >= 126 then bail (label ^ ": reply longer than expected");
        while Buffer.length pending < 2 + n do fill dl done;
        let f = take (2 + n) in
        if Char.code f.[0] <> 0x81 then
          bail (Printf.sprintf "%s: expected a text frame, got header byte 0x%02x"
                  label (Char.code f.[0]));
        String.sub f 2 n
      in
      let expect label want =
        let got = read_text label in
        if got <> want then bail (Printf.sprintf "%s: echoed %S, expected %S" label got want)
      in
      send fd (ws_client_frame ~fin:false ~opcode:0x1 "hel"
               ^ ws_client_frame ~fin:true ~opcode:0x9 "p"
               ^ ws_client_frame ~fin:false ~opcode:0x0 "lo "
               ^ ws_client_frame ~fin:true ~opcode:0x0 "world");
      expect "fragmented text message" "hello world";
      send fd (ws_client_frame ~fin:true ~opcode:0x1 "single");
      expect "unfragmented text after it" "single";
      send fd (ws_client_frame ~fin:false ~opcode:0x2 "ab"
               ^ ws_client_frame ~fin:true ~opcode:0x0 "cd");
      expect "fragmented binary message" "binary:abcd";
      send fd (ws_client_frame ~fin:true ~opcode:0x0 "stray");
      expect "continuation with no message open" "close:1002:unknown opcode"))

(* ── A WebSocket kept past its handler is closed ─────────────────────────── *)

let ws_kept_server_src = {|mod WsKeptE2e do
  needs IO.Process
  needs IO.NetListen
  needs IO.WebSocket
  needs IO.Mut

  fn kept() do Authority.must(Vault.open("wskeep")) end

  fn ws_keep(socket) do
    Vault.set(kept(), "s", socket)
  end

  fn router(conn) do
    match HttpServer.path_info(conn) do
    Cons("ws", Nil) -> WebSocket.upgrade(conn, fn s -> ws_keep(s))
    Cons("late", Nil) ->
      match Vault.get(kept(), "s") do
      Some(s) ->
        WebSocket.send_frame(s, TextFrame("LATE"))
        let r = match WebSocket.recv(s) do
          Close(code, _) -> "recv:close:" ++ int_to_string(code)
          _ -> "recv:other"
        end
        conn |> HttpServer.text(200, r)
      None -> conn |> HttpServer.text(200, "none")
      end
    _ -> conn |> HttpServer.text(200, "pong")
    end
  end

  fn port_from_env() do
    match Authority.must(Process.env("MARCH_TEST_HTTP_PORT")) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn main() needs IO.NetListen, IO.Process, IO.WebSocket, IO.Mut do
    let _t : Vault(WsSocket) = Authority.must(Vault.new("wskeep"))
    Authority.must(HttpServer.new(port_from_env())
    |> HttpServer.plug(router)
    |> HttpServer.listen())
  end
end
|}

(** The handler stores its WsSocket in a Vault and returns at once; a later
    HTTP request takes it out, sends a frame on it and reads from it.  The
    server must have closed the socket's box when the handler returned, so
    the send is a no-op and the read is Close(1001).  The interpreter used
    to leave the box open: its fd was closed and, reused by the later
    request's own connection, the "LATE" frame went to that client in place
    of its HTTP response (which never came). *)
let run_ws_kept_e2e ?(interpreted = false) ~variant ~slug ~evloop () =
  with_compiled_server ~interpreted ~variant ~slug ~evloop
    ~server_src:ws_kept_server_src (fun ctx ->
    let { bail; connect_or_bail; send; read_response; check_response; _ } = ctx in
    let deadline () = Unix.gettimeofday () +. 30.0 in
    let get label path ~exp_body =
      let fd = connect_or_bail label in
      Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
        send fd (Printf.sprintf
          "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n" path);
        let pending = ref "" in
        check_response label ~exp_status:200 ~exp_body
          (read_response fd pending ~deadline:(deadline ())))
    in
    (* Let every earlier connection close first, so the WebSocket's fd is
       the lowest free number and the /late connection gets it again. *)
    get "GET / first" "/" ~exp_body:"pong";
    Unix.sleepf 0.5;
    let w = connect_or_bail "WebSocket upgrade" in
    send w "GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n\
            Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
            Sec-WebSocket-Version: 13\r\n\r\n";
    let buf = Bytes.create 256 in
    (match Unix.select [ w ] [] [] 30.0 with
     | [], _, _ -> bail "no answer to the upgrade"
     | _ ->
       let n = Unix.read w buf 0 256 in
       if n < 12 || Bytes.sub_string buf 0 12 <> "HTTP/1.1 101" then
         bail (Printf.sprintf "upgrade refused: %S" (Bytes.sub_string buf 0 n)));
    Unix.sleepf 0.5;
    Unix.close w;
    Unix.sleepf 0.3;
    get "GET /late (a send and a recv on the kept socket)" "/late"
      ~exp_body:"recv:close:1001")

(* The first CPU this process may run on, from /proc/self/status
   ("Cpus_allowed_list:\t0-3,8"); None where there is no such file. *)
let first_allowed_cpu () =
  match open_in "/proc/self/status" with
  | exception Sys_error _ -> None
  | ic ->
    Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
      let rec go () =
        match input_line ic with
        | exception End_of_file -> None
        | l ->
          (try Scanf.sscanf l "Cpus_allowed_list: %d" (fun n -> Some n)
           with Scanf.Scan_failure _ | Failure _ | End_of_file -> go ()) in
      go ())

(** The event-loop server starts one loop per CPU the process may use, not
    per CPU of the machine.  It used the machine's count, so a container held
    to 4 of 14 CPUs ran 14 loops on them and its tail latency was many times
    worse.  Pinning is the half of this a test can set up without a cgroup. *)
let run_usable_cpus_e2e () =
  match first_allowed_cpu () with
  | None -> print_endline "  (no /proc/self/status: CPU pinning is Linux-only)"
  | Some cpu ->
    with_compiled_server ~on_cpu:cpu ~variant:"one usable CPU, event loop"
      ~slug:"onecpu" ~evloop:true ~server_src (fun ctx ->
        (* Started under a machine-wide count, this says "(14 threads". *)
        let log = ctx.read_log () in
        if find_from log "(1 threads, SO_REUSEPORT)" 0 = None then
          ctx.bail "a server pinned to one CPU did not start exactly one event loop")

let suites =
  [ ("http server (compiled, end-to-end)",
     [ Alcotest.test_case
         "event-loop server: one loop per usable CPU (compiled --opt 2)" `Quick
         run_usable_cpus_e2e;
       Alcotest.test_case "thread-pool server: HEAD response framing" `Quick
         (run_head_e2e ~variant:"HEAD, thread pool" ~slug:"headpool" ~evloop:false);
       Alcotest.test_case "event-loop server: HEAD response framing" `Quick
         (run_head_e2e ~variant:"HEAD, event loop" ~slug:"headevloop" ~evloop:true);
       Alcotest.test_case "interpreter server: HEAD response framing" `Quick
         (run_head_e2e ~interpreted:true ~variant:"HEAD, interpreter"
            ~slug:"headinterp" ~evloop:false);
       Alcotest.test_case
         "thread-pool server: a panicking handler gets a 500, the server \
          goes on (compiled --opt 2)" `Quick
         (run_panic_e2e ~variant:"panic, thread pool" ~slug:"panicpool" ~evloop:false);
       Alcotest.test_case
         "event-loop server: a panicking handler gets a 500, the server \
          goes on (compiled --opt 2)" `Quick
         (run_panic_e2e ~variant:"panic, event loop" ~slug:"panicevloop" ~evloop:true);
       Alcotest.test_case
         "interpreter server: a panicking handler gets a 500, the server goes on" `Quick
         (run_panic_e2e ~interpreted:true ~variant:"panic, interpreter"
            ~slug:"panicinterp" ~evloop:false);
       Alcotest.test_case
         "thread-pool server: 65 requests, bodies, keep-alive, pipelining, \
          process alive (compiled --opt 2)" `Quick
         (run_http_e2e ~variant:"thread pool (default)" ~slug:"threadpool"
            ~evloop:false);
       Alcotest.test_case
         "event-loop server (MARCH_HTTP_EVLOOP=1): 65 requests, bodies, \
          keep-alive, pipelining, process alive (compiled --opt 2)" `Quick
         (run_http_e2e ~variant:"event loop (MARCH_HTTP_EVLOOP=1)"
            ~slug:"evloop" ~evloop:true);
       Alcotest.test_case
         "thread-pool server: depot-shaped actor Pool from handler pthreads, \
          32-way burst, no leaked checkouts, flat RSS (compiled --opt 2)" `Quick
         (run_pooled_e2e ~variant:"pooled actor, thread pool" ~slug:"pooledpool"
            ~evloop:false);
       Alcotest.test_case
         "event-loop server: depot-shaped actor Pool from evloop pthreads, \
          32-way burst, no leaked checkouts, flat RSS (compiled --opt 2)" `Quick
         (run_pooled_e2e ~variant:"pooled actor, event loop" ~slug:"pooledevloop"
            ~evloop:true);
       (* One scheduler, as on a one-CPU machine (the default is one per
          CPU).  The server's main green thread used to hold its scheduler
          for the life of the server -- the thread-pool accept loop sat in
          select() on it, the event loop in pthread_join -- so no scheduler
          was left to run the checkout's Task.async and every pooled request
          hung (forgepm on a 1-vCPU host, December 2026). *)
       Alcotest.test_case
         "thread-pool server, one scheduler: depot-shaped actor Pool from \
          handler pthreads still answers (compiled --opt 2)" `Quick
         (run_pooled_e2e ~extra_env:[| "MARCH_NUM_SCHEDULERS=1" |]
            ~variant:"pooled actor, thread pool, 1 scheduler"
            ~slug:"pooledpool1s" ~evloop:false);
       Alcotest.test_case
         "event-loop server, one scheduler: depot-shaped actor Pool from \
          evloop pthreads still answers (compiled --opt 2)" `Quick
         (run_pooled_e2e ~extra_env:[| "MARCH_NUM_SCHEDULERS=1" |]
            ~variant:"pooled actor, event loop, 1 scheduler"
            ~slug:"pooledevloop1s" ~evloop:true);
       Alcotest.test_case
         "thread-pool server: SIGTERM with an idle keep-alive connection open \
          stops within seconds (compiled --opt 2)" `Quick
         (run_graceful_stop_e2e ~variant:"graceful stop, idle connection"
            ~slug:"stopidle" ~evloop:false ~mode:`Idle);
       Alcotest.test_case
         "thread-pool server: SIGTERM while a client keeps sending requests \
          answers `Connection: close` and stops (compiled --opt 2)" `Quick
         (run_graceful_stop_e2e ~variant:"graceful stop, busy connection"
            ~slug:"stopbusy" ~evloop:false ~mode:`Busy);
       Alcotest.test_case
         "thread-pool server: max_request_bytes(100000) serves a request at \
          the cap and answers 413 from the headers alone above it" `Quick
         (run_size_cap_e2e ~variant:"size cap, thread pool" ~slug:"capPool"
            ~evloop:false ~cap:(Some 100_000) ~effective:100_000);
       Alcotest.test_case
         "event-loop server: max_request_bytes(100000) serves a request at \
          the cap and answers 413 from the headers alone above it" `Quick
         (run_size_cap_e2e ~variant:"size cap, event loop" ~slug:"capEvloop"
            ~evloop:true ~cap:(Some 100_000) ~effective:100_000);
       Alcotest.test_case
         "event-loop server: MARCH_HTTP_MAX_REQUEST_BYTES overrides \
          max_request_bytes (and a cap below the 64 KB initial buffer holds)" `Quick
         (run_size_cap_e2e ~variant:"size cap, env override" ~slug:"capEnv"
            ~evloop:true ~extra_env:[| "MARCH_HTTP_MAX_REQUEST_BYTES=20000" |]
            ~cap:(Some 100_000) ~effective:20_000);
       Alcotest.test_case
         "thread-pool server: default cap is still 32 MiB (a 32 MiB request \
          is served, one byte more is refused)" `Quick
         (run_size_cap_e2e ~variant:"default cap, thread pool" ~slug:"capDefPool"
            ~evloop:false ~cap:None ~effective:(32 * 1024 * 1024));
       Alcotest.test_case
         "event-loop server: default cap is still 32 MiB (a 32 MiB request \
          is served, one byte more is refused)" `Quick
         (run_size_cap_e2e ~variant:"default cap, event loop" ~slug:"capDefEvloop"
            ~evloop:true ~cap:None ~effective:(32 * 1024 * 1024));
       Alcotest.test_case
         "thread-pool spawn_n: ready after bind, 8 requests with no leak, \
          then the child exits (compiled --opt 2)" `Quick
         (run_spawn_n_e2e ~variant:"spawn_n, thread pool" ~slug:"spawnnpool" ~evloop:false);
       Alcotest.test_case
         "event-loop spawn_n: ready after bind, 8 requests with no leak, \
          then the child exits (compiled --opt 2)" `Quick
         (run_spawn_n_e2e ~variant:"spawn_n, event loop" ~slug:"spawnnevloop" ~evloop:true);
       Alcotest.test_case
         "thread-pool server: a fragmented WebSocket message arrives as one \
          frame (compiled --opt 2)" `Quick
         (run_ws_fragment_e2e ~variant:"ws fragments, thread pool" ~slug:"wsfragpool"
            ~evloop:false);
       Alcotest.test_case
         "event-loop server: a fragmented WebSocket message arrives as one \
          frame (compiled --opt 2)" `Quick
         (run_ws_fragment_e2e ~variant:"ws fragments, event loop" ~slug:"wsfragevloop"
            ~evloop:true);
       Alcotest.test_case
         "interpreter server: a fragmented WebSocket message arrives as one frame" `Quick
         (run_ws_fragment_e2e ~interpreted:true ~variant:"ws fragments, interpreter"
            ~slug:"wsfraginterp" ~evloop:false);
       Alcotest.test_case
         "thread-pool server: a WebSocket kept past its handler is closed \
          (compiled --opt 2)" `Quick
         (run_ws_kept_e2e ~variant:"ws kept, thread pool" ~slug:"wskeptpool" ~evloop:false);
       Alcotest.test_case
         "event-loop server: a WebSocket kept past its handler is closed \
          (compiled --opt 2)" `Quick
         (run_ws_kept_e2e ~variant:"ws kept, event loop" ~slug:"wskeptevloop" ~evloop:true);
       Alcotest.test_case
         "interpreter server: a WebSocket kept past its handler is closed" `Quick
         (run_ws_kept_e2e ~interpreted:true ~variant:"ws kept, interpreter"
            ~slug:"wskeptinterp" ~evloop:false);
       Alcotest.test_case
         "interpreter spawn_n: 8 requests, then the child exits" `Quick
         (run_spawn_n_e2e ~interpreted:true ~variant:"spawn_n, interpreter"
            ~slug:"spawnninterp" ~evloop:false);
     ]);
  ]
