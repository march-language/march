(** HTTP/1.1 protocol conformance of the compiled March HTTP server, organised
    by the sections of RFC 9112 ("HTTP/1.1"), with the field rules it relies
    on from RFC 9110 ("HTTP Semantics").

    Every case sends raw bytes over a socket, so it can say things no HTTP
    client library would let it: a bare LF inside a header, two different
    Content-Lengths, a header line that starts with a space.  It checks the
    status of every response that comes back, how many come back, and whether
    the server closes the connection afterwards.

    Why the count and the close matter: the dangerous failures here are not
    wrong statuses but *extra* requests.  When a server and a proxy in front
    of it disagree about where a request ends, the bytes one of them treats
    as a body the other treats as the next request, and one client's request
    is served as if it came from the next client (request smuggling).  So a
    case like "Content-Length and Transfer-Encoding together" passes only if
    the server refuses it with 400, sends nothing else, and closes.

    The suite runs against both compiled server implementations (the thread
    pool and the event loop: MARCH_HTTP_EVLOOP=0/1, compiled at [--opt 2])
    and against the interpreter's server, a separate OCaml implementation
    (lib/eval/eval_net.ml), through the harness in [Test_http_native].  The
    interpreter answers one request per connection, so it skips the cases
    marked [persistent].  All cases of one variant
    share one server process, and every failing case is reported, not just
    the first.

    Sections not covered here: §4 (status line, server side only produces
    it), §7.2–§7.4 (transfer codings other than chunked, answered 501, which
    is tested under §6.1), §8 (incomplete messages), §10 (message/http), §11
    (TLS, see test_https_native.ml). *)

open Test_http_native

let server_src = {|mod HttpRfc9112 do

  needs IO.Process
  needs IO.NetListen

  fn router(conn) do
    match (HttpServer.method(conn), HttpServer.path_info(conn)) do
    (:get, Nil) -> conn |> HttpServer.text(200, "ok")
    (:post, Cons("echo", Nil)) -> conn |> HttpServer.text(200, HttpServer.req_body(conn))
    (:get, Cons("echo-header", Nil)) ->
      match HttpServer.get_req_header(conn, "x-echo") do
      Some(v) -> conn |> HttpServer.put_resp_header("x-echo", v) |> HttpServer.text(200, v)
      None -> conn |> HttpServer.text(200, "none")
      end
    (:get, Cons("split", Nil)) ->
      conn
      |> HttpServer.put_resp_header("x-split", "a\r\nset-cookie: injected=1")
      |> HttpServer.put_resp_header("x-lf", "b\nx-injected: 1")
      |> HttpServer.put_resp_header("bad name", "c")
      |> HttpServer.put_resp_header("x-fine", "d")
      |> HttpServer.text(200, "split")
    (:get, Cons("hints", Nil)) ->
      let conn = conn
        |> HttpServer.put_resp_header("x-final", "yes")
        |> HttpServer.send_early_hints([
          Header("Link", "</style.css>; rel=preload; as=style"),
          Header("Content-Length", "7"),
          Header("Transfer-Encoding", "chunked"),
          Header("Connection", "close"),
          Header("bad name", "ignored"),
          Header("x-invalid", "line\nbreak")
        ])
      let _ = if HttpServer.query_string(conn) == "delay" do sleep_ms(1000) else () end
      conn
      |> HttpServer.send_early_hints([Header("Link", "</app.js>; rel=preload; as=script")])
      |> HttpServer.text(200, "hinted")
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

(* ── Raw responses ──────────────────────────────────────────────────────── *)

type response = {
  status  : int;
  headers : (string * string) list;   (* names lowercased *)
  body    : string;
}

let header r name = List.assoc_opt name r.headers

(** Split complete responses off the front of [buf].  Returns them and
    whether [buf] ended exactly at a response boundary. *)
let parse_responses (buf : string) : response list * bool =
  let len = String.length buf in
  let rec go pos acc =
    if pos >= len then (List.rev acc, true)
    else
      match find_from buf "\r\n\r\n" pos with
      | None -> (List.rev acc, false)
      | Some hend ->
        let head = String.sub buf pos (hend - pos) in
        let lines = String.split_on_char '\n' head
                    |> List.map (fun l ->
                      let n = String.length l in
                      if n > 0 && l.[n - 1] = '\r' then String.sub l 0 (n - 1) else l) in
        (match lines with
         | [] -> (List.rev acc, false)
         | status_line :: hdr_lines ->
           let status =
             match String.split_on_char ' ' status_line with
             | _ :: code :: _ -> (try int_of_string code with _ -> -1)
             | _ -> -1 in
           let headers = List.filter_map (fun l ->
             match String.index_opt l ':' with
             | None -> Some (String.lowercase_ascii l, "")   (* a broken line: keep it visible *)
             | Some i ->
               Some (String.lowercase_ascii (String.sub l 0 i),
                     String.trim (String.sub l (i + 1) (String.length l - i - 1))))
             hdr_lines in
           let clen = match List.assoc_opt "content-length" headers with
             | Some v -> (try int_of_string v with _ -> 0) | None -> 0 in
           let bstart = hend + 4 in
           if bstart + clen > len then (List.rev acc, false)
           else go (bstart + clen) ({ status; headers; body = String.sub buf bstart clen } :: acc))
  in
  go 0 []

(** Send [req] on a fresh connection and collect what comes back: the
    responses, and whether the server closed the connection.  Reads until
    the server closes or [quiet] seconds pass with nothing new (bounded by
    [deadline] seconds overall). *)
let exchange (ctx : server_ctx) ?(quiet = 0.4) ?(deadline = 5.0) (req : string)
    : response list * [ `Closed | `Open ] * string =
  let fd = ctx.connect_or_bail "rfc9112 case" in
  Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ()) (fun () ->
    (try ctx.send fd req with _ -> ());
    let buf = Buffer.create 4096 in
    let chunk = Bytes.create 65536 in
    let t_end = Unix.gettimeofday () +. deadline in
    let rec loop last_data =
      let now = Unix.gettimeofday () in
      if now >= t_end || now -. last_data >= quiet then `Open
      else
        let wait = Float.min (t_end -. now) (quiet -. (now -. last_data)) in
        match Unix.select [ fd ] [] [] (Float.max 0.01 wait) with
        | [], _, _ -> loop last_data
        | _ ->
          (match Unix.read fd chunk 0 (Bytes.length chunk) with
           | 0 -> `Closed
           | n -> Buffer.add_subbytes buf chunk 0 n; loop (Unix.gettimeofday ())
           | exception Unix.Unix_error ((Unix.ECONNRESET | Unix.EPIPE), _, _) -> `Closed)
    in
    let state = loop (Unix.gettimeofday ()) in
    let raw = Buffer.contents buf in
    let resps, _ = parse_responses raw in
    (resps, state, raw))

(* ── Cases ──────────────────────────────────────────────────────────────── *)

type expect = {
  statuses : int list;                       (* every response, in order *)
  closed   : bool option;                    (* Some true: server must close *)
  check    : (response list -> string option) option;   (* extra assertion *)
}

let expect ?closed ?check statuses = { statuses; closed; check }

(* A refused request: exactly one 400, then the connection is closed, so no
   byte after it is ever read as another request. *)
let refused = expect ~closed:true [ 400 ]

(* [persistent]: the case needs a connection that stays open after a
   response (keep-alive, pipelining).  The interpreter's server answers one
   request per connection and closes, so it runs every other case. *)
type case = { section : string; name : string; req : string; exp : expect; persistent : bool }

let case ?(persistent = false) section name req exp = { section; name; req; exp; persistent }

let get ?(host = "Host: x\r\n") ?(extra = "") path =
  Printf.sprintf "GET %s HTTP/1.1\r\n%s%s\r\n" path host extra

let chunked body =
  "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" ^ body

let body_is want = (fun rs ->
  match rs with
  | r :: _ when r.body = want -> None
  | r :: _ -> Some (Printf.sprintf "body %S, want %S" r.body want)
  | [] -> Some "no response")

let cases = [
  (* §2.2 Message Parsing *)
  case ~persistent:true "2.2" "empty lines before the request line are ignored"
    ("\r\n\r\n" ^ get "/") (expect [ 200 ]);
  case "2.2" "a bare CR inside a field value is refused"
    (get "/" ~extra:"X-A: a\rb\r\n") refused;
  case "2.2" "a bare LF inside a field line is refused (no header smuggled through it)"
    (get "/echo-header" ~extra:"X-Echo: a\nX-Other: b\r\n") refused;
  case "2.2" "whitespace between the request line and the first field is refused"
    ("GET / HTTP/1.1\r\n Host: x\r\n\r\n") refused;

  (* §2.3 HTTP Version *)
  case "2.3" "HTTP/1.0 is served" "GET / HTTP/1.0\r\n\r\n" (expect ~closed:true [ 200 ]);
  case "2.3" "HTTP/1.0 skips early hints" "GET /hints HTTP/1.0\r\n\r\n"
    (expect ~closed:true ~check:(body_is "hinted") [ 200 ]);
  case "2.3" "a version with leading zeros is refused" "GET / HTTP/01.1\r\nHost: x\r\n\r\n" refused;
  case "2.3" "the version is case-sensitive" "GET / http/1.1\r\nHost: x\r\n\r\n" refused;
  case "2.3" "an unknown minor version is refused" "GET / HTTP/1.9\r\nHost: x\r\n\r\n" refused;

  (* §3 Request Line *)
  case "3" "a request line with four words is refused" "GET / HTTP/1.1 extra\r\nHost: x\r\n\r\n" refused;
  case "3" "two spaces between method and target are refused" "GET  / HTTP/1.1\r\nHost: x\r\n\r\n" refused;
  case "3" "a method that is not a token is refused" "G@T / HTTP/1.1\r\nHost: x\r\n\r\n" refused;

  (* §3.2 Request Target and Host *)
  case "3.2" "a control character in the target is refused" "GET /a\x01b HTTP/1.1\r\nHost: x\r\n\r\n" refused;
  case "3.2" "an HTTP/1.1 request without Host is refused" (get ~host:"" "/") refused;
  case "3.2" "an HTTP/1.1 request with two Hosts is refused" (get ~host:"Host: a\r\nHost: b\r\n" "/") refused;
  case "3.2" "an HTTP/1.0 request without Host is served" "GET / HTTP/1.0\r\n\r\n" (expect ~closed:true [ 200 ]);

  (* §5 Field Syntax (with RFC 9110 §5.5 Field Values) *)
  case "5.1" "whitespace between a field name and its colon is refused" (get "/" ~extra:"X-A : 1\r\n") refused;
  case "5.1" "a field name that is not a token is refused" (get "/" ~extra:"X(A): 1\r\n") refused;
  case "5.1" "leading and trailing whitespace is not part of a value"
    (get "/echo-header" ~extra:"X-Echo: \t v \t\r\n") (expect ~check:(body_is "v") [ 200 ]);
  case "5.2" "obsolete line folding is refused" (get "/" ~extra:"X-A: a\r\n b\r\n") refused;
  case "5.5" "a control character in a value is refused" (get "/" ~extra:"X-A: a\x01b\r\n") refused;
  case "5.5" "a DEL in a value is refused" (get "/" ~extra:"X-A: a\x7fb\r\n") refused;
  case "5.5" "a value with obs-text (bytes >= 0x80) is accepted"
    (get "/echo-header" ~extra:"X-Echo: caf\xc3\xa9\r\n") (expect ~check:(body_is "caf\xc3\xa9") [ 200 ]);

  (* §6 Message Body *)
  case "6.1" "Transfer-Encoding on HTTP/1.0 is refused"
    "POST /echo HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" refused;
  case "6.1" "a transfer coding this server does not decode gets 501 and a close"
    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
    (expect ~closed:true [ 501 ]);
  case "6.3" "chunked that is not the final coding is refused"
    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, gzip\r\n\r\n0\r\n\r\n" refused;
  case "6.1" "a Transfer-Encoding value is case-insensitive"
    "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
    (expect ~check:(body_is "hello") [ 200 ]);
  case "6.2" "Content-Length frames the body" "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello"
    (expect ~check:(body_is "hello") [ 200 ]);
  case "6.3" "Content-Length and Transfer-Encoding together are refused, nothing else served"
    ("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
     ^ get "/") refused;
  case "6.3" "two different Content-Lengths are refused, nothing else served"
    ("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nContent-Length: 30\r\n\r\n" ^ get "/")
    refused;
  case "6.3" "repeated identical Content-Lengths are served"
    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\nhi"
    (expect ~check:(body_is "hi") [ 200 ]);
  case "6.3" "a Content-Length with a sign is refused"
    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: +2\r\n\r\nhi" refused;
  case "6.3" "a Content-Length with trailing junk is refused"
    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 2x\r\n\r\nhi" refused;
  case "6.3" "a Content-Length list is refused"
    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 2, 2\r\n\r\nhi" refused;
  case "6.3" "an empty Content-Length is refused"
    "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length:\r\n\r\n" refused;
  case ~persistent:true "6.3" "a request with neither header has no body: what follows is the next request"
    ("POST /echo HTTP/1.1\r\nHost: x\r\n\r\n" ^ get "/") (expect ~check:(body_is "") [ 200; 200 ]);

  (* §7.1 Chunked Transfer Coding *)
  case "7.1" "a chunked body is decoded"
    (chunked "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n") (expect ~check:(body_is "hello world") [ 200 ]);
  case "7.1" "an empty chunked body"
    (chunked "0\r\n\r\n") (expect ~check:(body_is "") [ 200 ]);
  case "7.1.1" "chunk extensions are ignored"
    (chunked "5;name=val;flag\r\nhello\r\n0;last\r\n\r\n") (expect ~check:(body_is "hello") [ 200 ]);
  case "7.1.2" "trailer fields are read and dropped"
    (chunked "5\r\nhello\r\n0\r\nX-Checksum: abc\r\n\r\n") (expect ~check:(body_is "hello") [ 200 ]);
  case "7.1" "a chunk that holds a request is body, not a second request"
    (chunked (Printf.sprintf "%x\r\n%s\r\n0\r\n\r\n" (String.length (get "/missing")) (get "/missing")))
    (expect ~check:(body_is (get "/missing")) [ 200 ]);
  case ~persistent:true "7.1" "the request after a chunked one is served"
    (chunked "2\r\nhi\r\n0\r\n\r\n" ^ get "/missing")
    (expect ~closed:false ~check:(body_is "hi") [ 200; 404 ]);
  case "7.1" "a chunk size that is not hex is refused, nothing else served"
    (chunked "zz\r\nhello\r\n0\r\n\r\n" ^ get "/") refused;
  case "7.1" "chunk data longer than its size is refused, nothing else served"
    (chunked "2\r\nhello\r\n0\r\n\r\n" ^ get "/") refused;
  case "7.1" "a bare LF after a chunk size is refused"
    (chunked "5\nhello\r\n0\r\n\r\n") refused;
  case "7.1" "a chunk size past 64 bits is refused"
    (chunked "10000000000000000\r\nhello\r\n0\r\n\r\n") refused;
  case "7.1.2" "a malformed trailer field is refused"
    (chunked "0\r\nnot a field\r\n\r\n") refused;

  (* §9 Connection Management *)
  case ~persistent:true "9.3" "HTTP/1.1 connections persist by default" (get "/") (expect ~closed:false [ 200 ]);
  case "9.3" "HTTP/1.0 connections close by default" "GET / HTTP/1.0\r\n\r\n" (expect ~closed:true [ 200 ]);
  case ~persistent:true "9.3" "HTTP/1.0 with Connection: keep-alive persists"
    "GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n" (expect ~closed:false [ 200 ]);
  case "9.6" "Connection: close closes after the response"
    (get "/" ~extra:"Connection: close\r\n") (expect ~closed:true [ 200 ]);
  case ~persistent:true "9.3.2" "pipelined requests are answered in order"
    (get "/" ^ "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc" ^ get "/missing")
    (expect ~check:((fun rs ->
       match rs with
       | [ _; r; _ ] when r.body = "abc" -> None
       | _ -> Some "second response is not the echo of the second request"))
       [ 200; 200; 404 ]);
  case ~persistent:true "9.3.2" "an invalid request behind valid ones: they are served, it is refused, then close"
    (get "/" ^ "GET / HTTP/1.1\r\nHost: x\r\nX-A : 1\r\n\r\n" ^ get "/")
    (expect ~closed:true [ 200; 400 ]);

  (* RFC 9110 §5.5 on the way out: a value chosen by application code cannot
     end its line early. *)
  case "resp" "response headers with CR, LF or a non-token name are dropped, not written"
    (get "/split")
    (expect ~check:((fun rs ->
       match rs with
       | [ r ] ->
         let bad = List.filter (fun n -> List.mem_assoc n r.headers)
                     [ "set-cookie"; "x-injected"; "x-split"; "x-lf"; "bad name" ] in
         if bad <> [] then Some ("written: " ^ String.concat ", " bad)
         else if header r "x-fine" <> Some "d" then Some "x-fine missing"
         else if r.body <> "split" then Some (Printf.sprintf "body %S" r.body)
         else None
       | _ -> Some "want exactly one response"))
       [ 200 ]);
  case "RFC 8297" "only opted-in requests emit header-only 103s"
    (get "/hints" ~extra:"Connection: close\r\n")
    (expect ~closed:true ~check:(function
       | [first; second; final]
         when first.body = "" && second.body = ""
           && first.headers = ["link", "</style.css>; rel=preload; as=style"]
           && second.headers = ["link", "</app.js>; rel=preload; as=script"]
           && header final "link" = None && header final "x-final" = Some "yes"
           && final.body = "hinted" -> None
       | _ -> Some "expected only hint headers on the 103s and separate final headers and body")
       [ 103; 103; 200 ]);
  case ~persistent:true "RFC 8297" "pipelined requests keep early hints in order"
    (get "/" ^ get "/hints" ^ get "/" ~extra:"Connection: close\r\n")
    (expect ~closed:true [ 200; 103; 103; 200; 200 ]);
]

(* ── Runner ─────────────────────────────────────────────────────────────── *)

let run_case (ctx : server_ctx) (c : case) : string option =
  let resps, state, raw = exchange ctx c.req in
  let got = List.map (fun r -> r.status) resps in
  let problems = List.filter_map Fun.id [
    (if got <> c.exp.statuses then
       Some (Printf.sprintf "statuses [%s], want [%s]"
               (String.concat "; " (List.map string_of_int got))
               (String.concat "; " (List.map string_of_int c.exp.statuses)))
     else None);
    (match c.exp.closed, state with
     | Some true, `Open -> Some "connection left open, want closed"
     | Some false, `Closed -> Some "connection closed, want it kept open"
     | _ -> None);
    (match c.exp.check with Some f -> f resps | None -> None);
  ] in
  if problems = [] then None
  else
    let shown = if String.length raw > 600 then String.sub raw 0 600 ^ "…" else raw in
    Some (Printf.sprintf "§%s %s: %s\n    request:  %S\n    response: %S"
            c.section c.name (String.concat "; " problems) c.req shown)

let check_early_delivery (ctx : server_ctx) =
  let fd = ctx.connect_or_bail "early hints timing" in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    ctx.send fd (get "/hints?delay" ~extra:"Connection: close\r\n");
    let pending = ref "" in
    let read () = ctx.read_response fd pending ~deadline:(Unix.gettimeofday () +. 5.) in
    let status, body, head = read () in
    ctx.check_response "first hint" ~exp_status:103 ~exp_body:"" (status, body, head);
    if not (String.starts_with ~prefix:"http/1.1 103 early hints\r\n" head) then
      ctx.bail ("wrong status line: " ^ head);
    let readable, _, _ = Unix.select [fd] [] [] 0. in
    if !pending <> "" || readable <> [] then
      ctx.bail "the first 103 arrived with the responses generated after the handler slept";
    ctx.check_response "second hint" ~exp_status:103 ~exp_body:"" (read ());
    ctx.check_response "final response" ~exp_status:200 ~exp_body:"hinted" (read ()))

let run_suite ?(interpreted = false) ~variant ~slug ~evloop () =
  with_compiled_server ~interpreted ~variant ~slug ~evloop ~server_src (fun ctx ->
    let cases = if interpreted then List.filter (fun c -> not c.persistent) cases else cases in
    let failures = List.filter_map (run_case ctx) cases in
    check_early_delivery ctx;
    (* The server must survive every case. *)
    (match ctx.child_status () with
     | `Alive -> ()
     | st -> ctx.bail ("server died during the RFC 9112 cases: " ^ ctx.describe_status st));
    if failures <> [] then
      ctx.bail (Printf.sprintf "%d of %d RFC 9112 cases failed:\n  %s"
                  (List.length failures) (List.length cases)
                  (String.concat "\n  " failures)))

let suites =
  [ ("http/1.1 RFC 9112 conformance (compiled, end-to-end)",
     [ Alcotest.test_case "thread-pool server (MARCH_HTTP_EVLOOP=0)" `Quick
         (run_suite ~variant:"RFC 9112, thread pool" ~slug:"rfc9112pool" ~evloop:false);
       Alcotest.test_case "event-loop server (MARCH_HTTP_EVLOOP=1)" `Quick
         (run_suite ~variant:"RFC 9112, event loop" ~slug:"rfc9112evloop" ~evloop:true);
       Alcotest.test_case
         "interpreter's server (lib/eval/eval_net.ml), one request per connection" `Quick
         (run_suite ~interpreted:true ~variant:"RFC 9112, interpreter"
            ~slug:"rfc9112interp" ~evloop:false);
     ]);
  ]
