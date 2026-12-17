# Changelog

All notable changes to March are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.0.0/); versions follow
[Semantic Versioning](https://semver.org/).

This file starts at the point March adopted a changelog (2026-07-21).
Implementer-level detail on every change (including everything that shipped
before this file existed) lives in `specs/progress/` and `specs/todos/`;
git log is authoritative for exact commits.

**Past releases.** Older releases live in one file each under [`changelog/`](changelog/):

- [0.5.0](changelog/0.5.0.md) - 2026-10-13
- [0.4.0](changelog/0.4.0.md) - 2026-09-10
- [0.3.0](changelog/0.3.0.md) - 2026-08-23
- [0.2.0](changelog/0.2.0.md) - 2026-07-23
- [0.1.1](changelog/0.1.1.md) - 2026-07-21

## [Unreleased]

### Added

- **Channels: a `join` now starts a channel.** `Channel.handler(join, handle_in, handle_info, leave)` builds a channel from four callbacks over a state of any type, and `ChannelSocket.plug_for` starts one channel process per joined topic on a connection: the join is answered with the callback's `Ok` or its `Err` reason, client events get the handler's `reply` with its state carried from one event to the next, `phx_leave` is answered and followed by `phx_close`, a second join on a topic closes the first, and a closed socket runs every joined channel's `leave` with `"disconnect"`. `ChannelSocket.push(pid, event, payload)`, `info` and `close` reach a channel from elsewhere (`Channel.socket_channel_pid(socket)` is its pid). Compiled programs only: interpreted, a channel process gets no turn while the socket loop waits for a frame. Not yet: `connect_fn` is still never called, only the V1 object envelope is spoken (phoenix.js defaults to V2), PubSub broadcast does not reach these channels, and a callback that panics ends the whole program.
- **`always_affine type`.** The affine twin of `always_linear type`: every binding of the
  type, in every module, may be used at most once and may be dropped, with no `affine`
  qualifier at any use site. `always_affine opaque type` keeps the constructors private.
  `HttpClient.Connection` is now declared this way, so a function that takes a plain
  `HttpClient.Connection` parameter can no longer copy it (`linear_used_twice`).
  `always_affine` is a new keyword and can no longer be used as a name.

- **`IO.read_line_opt()`.** Reads a line from stdin like `IO.read_line()`, but returns
  `None` at end of input, so a blank line (`Some("")`) and end of input can be told apart.
  `IO.read_line()` still returns `""` for both.
- **`HttpServer.send_early_hints(conn, headers)`** lets a handler opt in to sending
  a header-only `103 Early Hints` response before it prepares the final HTTP/1.1 response.

- **Runnable standard-library examples.** The module docs include complete
  programs for collections, protocols, IO and browser APIs. The doctest sweep
  runs the native programs and compiles the browser examples.

- **More standard-library guarantees.** Range constructors expose their exact bounds
  and step to the refinement checker. List, Option and Tuple constructors expose
  result lengths or length bounds. New verified lemmas cover Option and Result
  fallbacks, conversion of successful results to options, HTTP status classes and global
  process identity.

- **`Math.infinity()`, `Math.neg_infinity()` and `Math.nan()`.** Float division by zero
  stops the program in March, so `1.0 / 0.0` was never a way to get an infinity; these name
  the IEEE 754 special values instead of `Math.sqrt(-1.0)` or `Math.log(0.0)`. Test for
  them with `float_is_nan` and `float_is_infinite`.
- **More stdlib types support `==`.** `Json.JsonValue`, `GlobalPid.Pid`, `Config.Error`,
  `Authority.CapEntry`, `AhoCorasick.Match`, `Merkle.MerkleTree`, `Trace.Limit`,
  `JsonStream.Event` and the
  cluster and node types (`ClusterNode.NodeEvent`, `NodeSend.Delivery`, `Handshake.Hello`, and
  others; 26 in all) now derive `Eq`, so they can be compared with `==` and inside
  `Option`/`Result`/`List`.
- **`Json.parse_members`** parses a JSON object and returns each member with the text its
  value was written with, so one member can be passed on unchanged while the others are
  decoded.
- **`Json.parse` is about twice as fast.** A document the March parser would accept is now
  validated and built in one native C pass (`json_parse_fast`: a validation pass that
  allocates nothing, then a build pass, both iterative). For anything else, an error or
  nesting past the limit, it hands over to the March parser, which finds the same error and
  words the same message, so `Err` messages are unchanged. Numbers are converted exactly as
  `string_to_float` converts them. On 256 request bodies of 2-24 KiB, a parse (freeing the
  value included) went from about 107 µs to 57 µs. The interpreter and the JavaScript
  backend have no fast path and use the March parser as before.
- **New `Gen` generators for property tests: `Gen.byte`, `Gen.bytes`, `Gen.unicode_char`,
  `Gen.unicode_string` and `Gen.float_special`.** `unicode_char` gives any Unicode scalar
  value (never a surrogate), weighted so 1-, 2-, 3- and 4-byte UTF-8 and edge cases such as
  NUL, the BOM and U+10FFFF all come up; it shrinks toward `'a'`. `bytes` covers all 256
  byte values, including ones that are not valid UTF-8. `float_special` produces NaN, both
  infinities, `-0.0`, subnormals and the largest finite values about a third of the time,
  and shrinks them to `0.0`.
- **`Process.os_pid(p)` returns a spawned child's operating-system process id** (`Ok(pid)`,
  or `Err(Closed)` after `wait_proc`). `Process.pid()` is still this process's own id. Before,
  getting a child's pid took a shell wrapper that printed it.
- **The HTTP server reads chunked request bodies.** A request sent with
  `Transfer-Encoding: chunked` reaches the handler with its body decoded, in compiled code
  (thread pool and event loop) and in the interpreter. Chunk extensions are ignored and
  trailer fields are dropped. Malformed framing gets a 400 and a closed connection, the
  request size limit (413) covers chunked bodies, and a request pipelined after a chunked
  one is served. A final coding other than `chunked` is refused with 400 (RFC 9112 §6.3), and
  `gzip, chunked` still gets 501. Before, every `Transfer-Encoding` got 501.
- **A grant in a dependency's own `forge.toml` now applies.** When package A's manifest
  grants its dependency B a scope, A's calls into B run under it, and the compiler checks
  every function of A against it (`dep_grant_exceeded` at A's manifest line). Your own
  calls into B are not limited by A's grant. A B function A hands out as a value keeps the
  grant. Enforced in compiled code, `--jit`, JavaScript, the interpreter and the REPL;
  `forge audit` reports these grants as applied.
- **A WebSocket whose peer vanished is now closed: the runtime turns on TCP keepalive for
  every upgraded socket.** A client that disappears without a FIN or RST (machine gone,
  network dropped) used to leave the socket `ESTABLISHED` and its handler parked in `recv`
  forever. Now the kernel probes a quiet socket, and when the probes go unanswered the
  handler's `recv` returns `Close(1001, "going away")` and later sends fail. With the
  defaults that takes about 90 s: `MARCH_WS_KEEPALIVE_IDLE` (seconds of silence before the
  first probe, default 60), `MARCH_WS_KEEPALIVE_INTERVAL` (seconds between probes, default
  10) and `MARCH_WS_KEEPALIVE_COUNT` (unanswered probes, default 3). On Linux,
  `TCP_USER_TIMEOUT` is set to the same total, so a peer that dies with data still
  unacknowledged is caught too. `MARCH_WS_KEEPALIVE_IDLE=0` turns it off. Valid ranges are
  IDLE 0..32767, INTERVAL 1..32767 and COUNT 1..127 (Linux's limits, on every platform); a
  value that is not a whole number or is out of range falls back to its default. The
  variables are read once per process. **On Linux a peer that stops reading may be closed
  too:** if our data is blocked on its full receive window for longer than idle + interval ×
  count (90 s by default), the kernel resets the connection like a dead peer's, although
  the peer answers every probe (the zero-window probe timer honours `TCP_USER_TIMEOUT` from
  its first probe). Raise the variables if such peers must survive. It applies to `ws://`
  and `wss://`, on the green-thread and `MARCH_WS_OS_THREADS=1` paths, and adds no timer
  and no per-frame work. Plain HTTP connections are unchanged. Test:
  `test/test_ws_keepalive.sh` (Linux with `sudo iptables`; it skips elsewhere).
- **`WebSocket.abort(socket, code, reason) : Bool` ends a connection now, from any task,
  without parking.** It drops the socket's queued frames (a `send_frame` waiting on them
  returns, unsent), makes one non-blocking attempt to send `Close(code, reason)` (skipped if
  a frame is half written, and over `wss://` unless the queue was empty), and shuts the
  socket down: a task blocked in `recv` gets `Close(1001)` at once, `select` returns, and
  later sends are refused. It
  returns `true` for the call that closed the socket and `false` if it was already closed,
  so a broadcaster can evict a peer that fell behind (`send_queued` returned `false`)
  exactly once, with no bookkeeping. Safe concurrently with the socket's own handler and
  with the server's teardown: it holds a use of the socket handle, which the teardown
  waits for (up to 2 s) before closing the descriptor, and it shuts the socket down only
  while the teardown has not started, so even an abort stalled past that wait never touches
  a descriptor number the server has closed and reused. `code` is refined to the close codes an endpoint may send
  (RFC 6455 7.4: 1000-1003, 1007-1014, 3000-4999); the runtime sends 1011 for anything
  else that reaches it. Test: `test/test_ws_abort.sh`.
- **`WebSocket.send_queued(socket, frame) : Bool` sends without ever parking the caller.**
  Each WebSocket, `ws://` and `wss://`, has a FIFO send queue: `send_queued` appends the frame (sharing
  its string, no copy), writes what the socket takes at once, and leaves the rest to a
  background flusher task, so a broadcast to many sockets is never held up by one slow
  client. It returns `false` (frame not queued) once more than `MARCH_WS_SENDQ_MAX` bytes
  (default 1 MiB) would sit behind a peer that stopped reading, or the socket is closed.
  `send_frame` goes through the same queue and still returns once its frame is written,
  so frames from both leave in call order. Over `wss://` each frame is encrypted as it is
  queued and the queue holds its TLS records, with the same cap (checked on the frame's
  size before encryption), so slow-client eviction works there too; earlier, a `wss://`
  `send_queued` could park the caller until the peer read everything and was never
  refused. Incoming frames are unmasked 16 bytes at a time (NEON / SSE2). Tests:
  `test/test_ws_sendq.sh`, `test/test_wss_sendq.sh`.

- **The reload socket answers `SLOTS`; `forge hot-reload status` and `forge deploy --plan` show
  the dispatch table's fill, and a nearly full table plans a compaction.** `SLOTS` reports
  `base`, `added`, `max`, `slot_bytes` and `images`; forge prints `Slots: 412 base, 37 added; 90
  patch images mapped` under "Patch stack:" (and per node in the plan's section 6, over ssh).
  When `added * 10 >= max * 9` on a node, the plan rebuilds that build's base image like
  `--compact`, so the added slots are folded back into the base table. An older server's
  `ERR unknown_command` simply shows no line.

- **`forge deploy hot` registers functions that are new since the server's last restart.**
  A new slot function the patch declares gets its own dispatch slot at deploy
  (`registering N new function(s): ...`), and its running callers are redeployed with it; it no
  longer needs a restart or ships only inside its callers. `--no-new-slots` (on `forge deploy hot`
  and `forge deploy`) keeps the old carrier path. A node whose slot table is full
  (`ERR slot_limit`) or out of memory (`ERR slot_alloc`) changes nothing, and forge retries it on
  the carrier path and suggests `forge deploy --compact`; through the control plane the release
  step halts with that advice. A deploy that activates more than 256 functions (one batch) is
  refused before anything is sent.

- **`HttpServer.max_request_bytes(server, n)`**: the most one request (request line,
  headers and body) may take, default 32 MiB as before; `MARCH_HTTP_MAX_REQUEST_BYTES`
  overrides it at run time. It is enforced before any plug, on every route: a request
  whose `Content-Length` passes the limit is answered `413 Payload Too Large` as soon as
  its headers arrive, without its body being read into memory, so concurrent oversized
  uploads can no longer make a server buffer 32 MiB each before authentication runs.
  Both server modes, plain and TLS.

- **`File.append_sync(path, data)`**, a durable `File.append`: it forces the data to stable
  storage (fsync, or `F_FULLFSYNC` on macOS) before returning `Ok`, under the same `IO.FileWrite`
  check; when the call creates the file it syncs the parent directory as well, so the new file
  itself survives a crash. For logs whose loss after a reported success matters, such as an
  audit trail. Plain `append` is unchanged in cost; fsync on every call is a device flush, so it
  stays opt-in.

### Changed

- **Channel wire names are plain.** The protocol events are `join`, `leave`, `reply`, `error` and `close` (they were `phx_join`, `phx_leave`, `phx_reply`, `phx_error` and `phx_close`), and the heartbeat is the event `heartbeat` on the topic `march` (it was the topic `phoenix`). A client written for the old names must be updated. These five event names and the topic `march` are reserved: a client `join` or `leave` never reaches `handle_in`.
- **`ChannelSocket.route_msg` is pure and takes three arguments.** `route_msg(active, msg, routes)` returns `(active, action)`, where the `SocketAction` is `SendMsgs(msgs)`, `StartChannel(handler, old_pid)` or `Forward(pid)`, and sends nothing itself; it was `route_msg(active, msg, routes, cfg, transport_pid)`, returned only the registry and cast its replies to `transport_pid`. A `phx_join` no longer registers the transport pid as the topic's channel.
- **`Channel.channel_route` takes the handler: `channel_route(pattern, name, handler)`.** The handler is a value from the new `Channel.handler`; the two-argument form, whose handler name was never resolved to code, is gone. `Channel.route_handler` still returns the name, and `Channel.route_channel` the handler.
- **Breaking: `HttpClient.with_connection` hands its callback a connection, not a
  `do_request` function.** Send a request with `HttpClient.request_on(conn, req)`, which
  returns `(conn, result)`: the connection to use for the next request, and the result.
  The connection is affine, so using an old `conn` again is a compile error
  (`linear_used_twice`); dropping it, for example on a `let?` early return, is fine. This
  fixes keep-alive after a failed request: the connection a retry opened is now reused by
  the requests after it (three requests after one dropped connection cost two connections,
  not four). To migrate, replace `fn do_request -> ... do_request(req) ...` with
  `fn conn -> let (conn, r) = HttpClient.request_on(conn, req) ...`, rebinding `conn` at
  each request. `HttpClient.close(conn)` is new and optional: it closes the connection at
  a known point (a connection opened by a retry is otherwise closed when its `conn` is
  dropped, which the interpreter does at a later garbage collection).

- **Stricter: an `affine` value, or one marked `linear` where it is bound, keeps its mark
  when it is moved.** A tuple, list or variant that holds one is affine (or linear) itself,
  so `let p = (c, 1)` can no longer be destructured twice to get two copies of `c`
  (`linear_used_twice`). Such a value can no longer be passed to, or returned through, a
  function that is generic in it, such as `fn dup(x : a) : (a, a)` or a callback result
  `with_conn(fn conn -> conn)` (`linear_generic_param`); before, it came back as an ordinary
  value. This was already the rule for `always_linear` types. To fix a newly rejected
  program, use each holder once, or mark the generic parameter `linear x : a`. A function
  whose parameter is written with the plain type still receives an ordinary value.
- **`ChannelSocket.route_msg` is pure and takes three arguments.** `route_msg(active, msg, routes)` returns `(active, replies)`, the messages to send back to the client, and sends nothing itself; it was `route_msg(active, msg, routes, cfg, transport_pid)`, returned only the registry and cast its replies to `transport_pid`. A `phx_join` no longer registers the transport pid as the topic's channel.
- **`to_string` quotes a String inside a list, option, result or tuple.**
  `to_string(["a", "b"])` is now `["a", "b"]` (was `[a, b]`), `Some("a")` prints `Some("a")`
  (was `Some(a)`) and `("a", 1)` prints `("a", 1)` (was `(a, 1)`), with `"`, `\` and
  newlines escaped, the way a String inside a record or a constructor already printed. So
  `["a, b"]` and `["a", "b"]` no longer print the same. A top-level String is unchanged:
  `to_string("a")`, `println("a")` and `"${s}"` still give `a`. This applies to `println`,
  `show`, `str`, `inspect`, `debug` and string interpolation, on the interpreter, compiled
  code and `--target js` alike. Code that compares or parses the printed form of a
  container of Strings needs updating.
- **A failed property prints String inputs quoted.** A `Check.all` report shows
  `s = "hello"` and `xs = ["a"]` where it showed `s = hello` and `xs = [a]`.

- **The HTTP server scales better across cores.** Requests on different cores used to
  write the same counters: reference counts of the handler pipeline and its route table,
  the process registry's lock, memory-reclamation and code-version bookkeeping. They no
  longer do. For a small routed `GET` on 8 cores, CPU time per request fell from about
  15 to 7.5 microseconds; on one core it is unchanged. The pipeline passed to
  `HttpServer.listen` is now kept until the process exits.
- **The HTTP server starts one event loop per CPU it may use**, not per CPU of the
  machine. In a container limited to 4 of 14 CPUs it used to start 14, which made its
  slowest responses several times slower. `MARCH_HTTP_EVLOOP_THREADS` still sets the
  number by hand.
- **Faster reflection reports and native checks of library files.** Reflection reports
  reuse termination certificates from refinement checking when possible. Capability-only
  file checks start from the library's own functions and lower the standard-library
  bodies those functions reach.
- **`String.split(s, "")` splits into characters (code points), not bytes.** A multi-byte
  character such as `é` or an emoji stays whole instead of being cut into invalid one-byte
  strings. A byte that is not valid UTF-8 is a piece of its own. `String.fold_split` and
  `String.fold_split_ranges` follow the same rule.
- **An idle March process now sleeps instead of waking every millisecond.** With no
  green thread running, the schedulers and the preemption daemon used to wake about 1,000
  times a second each (2-3% of a core per thread on a small VM). After about 50 ms of
  idleness they now doze: the daemon until the next timer is due (at most 250 ms), the
  schedulers until work arrives. Timers, `sleep_ms` and work stealing still wake on time.
  On macOS the doze waits on a kqueue timer the kernel does not coalesce, since an ordinary
  timed wait there can end up to 100 ms late.
- **The HTTP request parser now uses NEON on arm64**, which until now ran only the
  scalar byte loop (x86-64 already had SSE4.2). On both, the parser now finds and
  validates the request target, each header name and each header value in one vector
  pass, instead of finding the delimiter and then re-checking every byte. Parsing is
  1.6–2.1× faster on Apple silicon (a 1.1 KB browser request: 592 → 289 ns); x86-64
  has not been benchmarked on real hardware yet. Results are unchanged: the
  tests build the parser a second time with SIMD forced off and check that the two agree
  on 300,000 fuzzed requests and on every byte value at every offset of each field.
- **`float_to_string` (and `print_float`, which shares its formatter) is about 2× faster
  in compiled code, with unchanged output.** It still prints `%.12g`
  (plus a `.` on a bare integer), but no longer calls `snprintf` for it: it rounds the
  float's shortest round-trip digits to 12 and lays them out as `%g` does. That gives the
  same text except within a hair of a 12-digit rounding midpoint, and there (and for
  subnormals) it still uses `snprintf`; realistic values almost never are. ~200 → ~90 ns
  per call (including the String), 65 vs 183 ns for the formatting alone; 16 million
  values, midpoints included, compared byte-for-byte against `snprintf`.
- **JSON numbers are exact, and written as JavaScript writes them.** `Json.to_string`
  wrote a non-integral number with `float_to_string`'s 12 significant digits, so it lost
  precision: `0.1 + 0.2` came out `0.3`, `3.141592653589793` as `3.14159265359` and
  `1e15 + 0.3` as `1e+15`, and `Json.parse` of the text gave a different Float. Numbers are
  now the shortest decimal that reads back as exactly the same Float, laid out as
  `JSON.stringify` lays them out: `0.30000000000000004`, `1e-7` (was `1e-07`),
  `100000000000000000000` (was `1e+20`) and `4700000000000000000` (was `4.7e+18`); integral
  values below 2^53 and NaN / infinities (`null`) are unchanged. Compiled code, the
  interpreter and JavaScript write the same text. The new `json_number_string` builtin does
  it in ~40 ns per number (Schubfach digits), against ~146 ns for the old `%.12g`, so a
  100-object response encodes in ~15 µs instead of ~23. `float_to_string` and `show` are
  unchanged. Code that compares JSON text containing floats may need its expected strings
  updated.
- **`Json.to_string` is about 4× faster on arrays and objects.** A new
  `json_encode_value` builtin walks the value once in C and writes one buffer, made into
  one String at the end, instead of building a list of pieces (a String per value plus
  the `,` and `:` literals), reversing it and joining it. Strings are scanned for bytes to
  escape 16 at a time (NEON on arm64, SSE2 on x86-64). A 100-object, 31 KB response:
  ~100 → ~23 µs. Output is byte-identical (`test/native/json_encode_value.march` pins it
  to the old encoder) in compiled code, the interpreter and JavaScript.
- **Pages with many dynamic links render about 2.6× faster.** A `~H` hole in a URL path or
  query (`href="/users/${id}"`, `?q=${term}`) was percent-encoded twice over, once to size
  the output and once to write it, a byte at a time. It is now one pass: a 256-entry table
  for the bytes to keep, with 16-byte runs of them checked by one vector compare (NEON on
  arm64, SSE2 on x86-64) and copied whole. A 100-row list with 5 such links per row:
  19.7 → 7.6 µs. Output is unchanged (`test/test_ctx_escape.c` checks the new encoder
  against a byte-by-byte reference on every length around the chunk size, every byte
  value and 200,000 seeded inputs).
- **Remote actor messages are 2.5–3× faster.** `Node.send`, `Node.enqueue` and the
  cluster node's data-connection reader now build and read ACTOR_MSG frames as `Bytes`
  instead of a `List(Int)` per byte. Measured over loopback, message in to message out:
  64 B 29 → 9 µs, 1 KiB 172 → 61 µs, 16 KiB 2.5 → 1.0 ms (`bench/node_send_frames.march`).
  The bytes on the wire are unchanged, so nodes on either side of the upgrade talk to each
  other. New `Bytes` forms beside the `List(Int)` ones: `Msgpack.int_bytes` / `str_bytes` /
  `bin_header_bytes` / `array_header_bytes` and the readers `read_int` / `read_str` /
  `read_bin` / `read_array_header`; `NetFrame.encode_bytes` and `body_length_at`;
  `NodeSend.encode_msg_bytes` and `decode_msg_bytes`.
- **A dependency grant now judges every impl a call can reach.** A call of a granted
  package's interface method from generic code (`fn go(x : a) : String when Announce(a)`),
  a method passed as a value through a generic function, and a method whose dispatch type
  is not its first parameter (`tag(1, label)`) reached the package's impl without
  `--check` judging it; only the run-time grant frame stood behind it. The check now reads
  the dispatch type the type checker solved for the interface's type variable, and when
  that type is not known it counts every impl of the method in the package. A program
  that passed before may now get `dep_grant_exceeded`.
  That includes a generic function only ever called on your own types: annotate its
  parameter (`fn go(x : Mine)`), as the error's hint says.
- **Fewer allocations per HTTP request.** The runtime builds each request's `Conn`
  with shared, never-freed `Nil`, `""` and `NoUpgrade` values and shares the strings for
  common header names (`Host`, `Accept`, …, exact spelling only), instead of allocating them
  per request. `HttpServer.get_req_header` and `get_resp_header` compare names byte by byte
  rather than lowercasing every header they pass. `Logger.format_json` quotes strings with
  `json_quote_string` (one pass, not five `replace_all`s) and joins each line once, and
  `Logger.level_from_string` skips lowercasing for the spellings `level_to_string` writes.
  The `Conn` type and every accessor are unchanged. A Bastion plaintext request with request
  logging went from 143 to 114 allocations, and pipelined it went from 8.4 to 6.5 µs of CPU
  (133k → 167k req/s on an M-series Mac).

- **`Json.to_string` is faster.** Strings are quoted and escaped
  by a new `json_quote_string` builtin in one C pass, where the March escaper made two calls
  per byte, and an array or object is written as one list of pieces joined once instead of
  a string per value concatenated into its parent. The output is byte-for-byte the same.
  A Bastion route returning 100 three-field objects went from 93 to 82 µs of CPU per
  request (11.9k → 13.6k req/s on an M-series Mac); the rest of its cost is building and
  freeing the `JsonValue` tree and writing the response.

- **Idle WebSockets cost about half the memory.** A parked green thread's resident cost is
  its stack, and three things inflated it. A green thread's context started its stack at
  `MARCH_STACK_INITIAL` (4 KiB) below the top of a committed page that is 16 KiB on Apple
  silicon, so 12 KiB sat unused above it and it faulted into a second page after 4 KiB; it
  now gets the whole committed page. The `ws://` read path carried the 16 KiB ciphertext
  buffer of the `wss://` path in its frame; that path is now a separate function. And a
  stack never shrank: a proc about to park on a socket (`march_sched_wait_fd`) now gives
  back the pages below the frames it is using (at most once a second, and again after each
  minute it stays parked), and a dead proc's stack is discarded when it is retired rather
  than when it is reused. Measured on macOS/arm64 with 1,000 idle echo WebSockets:
  36 KB → 20 KB of footprint each, and 40 MB → 9 MB once they have all closed;
  `test/test_ws_many.sh 8000` reports 34 → 18 KB/conn.
- **Idle HTTP connections cost less memory.** The event-loop server's keep-alive
  connection now holds about 300 bytes of heap while idle, down from about 560: the
  slots for results parked behind a deferred write are allocated only while a write is
  deferred. A connection that once had to queue a response for a slow reader no longer
  keeps its 24 KB write block for the rest of its keep-alive life; the block is freed
  as soon as the write drains (measured: 25 KB → 0.6–0.9 KB per such connection).
  Connection deadlines (idle, header, body, write, TLS handshake) now live in a
  per-thread timing wheel instead of a binary heap, so entering a phase or resetting a
  deadline is O(1) at any connection count; a deadline fires at most 32 ms late, never
  early. When a loop thread is about to block after at least 1 MiB of connection memory
  was freed (at most once a second), the server asks malloc to return empty pages to the
  OS (`malloc_zone_pressure_relief` on macOS, `malloc_trim` on glibc) and each loop
  thread collects its mimalloc heap, so resident memory falls back after a burst.

- **Upgraded WebSockets run on green threads instead of one OS thread each.** A compiled
  server now holds well past the old macOS cap of 9187 concurrent WebSockets (12000 tested at
  35 KB RSS per connection, down from ~90-140 KB), pool-mode workers are no longer held for a
  WebSocket's lifetime, and a panic in a WebSocket handler closes that connection instead of
  exiting the process (the handler's code after the panic does not run, and nothing sees a
  Close frame, so cleanup a framework does when the handler returns is skipped).
  `MARCH_WS_OS_THREADS=1` restores the OS-thread behaviour. Because a WebSocket no
  longer holds a pool worker, the pool's `max_conns` no longer bounds how many WebSockets
  a server holds: only the descriptor limit and memory do. At large counts on Linux, each
  green thread's stack takes about two memory mappings, so `vm.max_map_count` must be at
  least about 2x the connection count (for 1M WebSockets, `sudo sysctl -w
  vm.max_map_count=2200000`; the default 65530 stops near 30k). Size the per-socket send
  backlog too: `MARCH_WS_SENDQ_MAX` (default 1 MiB) is a cap per socket, so lower it at
  large counts (for example `65536` at 1M sockets); a `wss://` backlog is a private copy of
  the ciphertext per socket, not a shared string.

- **Green threads switch without system calls on aarch64 and x86_64 (macOS and Linux).** The
  scheduler's `swapcontext` is replaced by a small assembly switch that saves the callee-saved
  registers and the stack pointer. `swapcontext` also saved and restored the signal mask on
  every switch; on macOS that cost three system calls. A hosted spawn, run and reap
  (`test_scheduler_host`) drops from 1.6 µs to 0.12 µs on an M-series Mac. Other targets and
  ASan/TSan builds keep `ucontext`, and so does a build with `-DMARCH_UCONTEXT`.

- **A wake made by a green thread runs on the waker's own scheduler next, instead of waking an
  idle one.** An actor call and its reply now stay on one thread. With a Depot pool smaller
  than the requests in flight (2/8 at 32 connections, `/db`), CPU per request drops from about
  200 µs to 163 µs at the same throughput (137 µs with the new context switch). After 16 such runs in a row a scheduler serves the
  global queue, and an idle scheduler takes a woken proc whose waker keeps running.
  `MARCH_SCHED_RUNNEXT=0` turns it off.

- **The HTTP event loop runs each batch of request handlers as a green thread, so handlers that
  wait (on a database, `sleep_ms`, a socket) no longer hold up the loop.** The loop thread hosts
  the green thread itself (`march_sched_host_*` in `march_scheduler.h`). A batch that never parks
  finishes in place, on the loop thread, at about 1 µs of overhead (the host reuses up to 32 small
  stacks). A batch that parks frees the loop for other connections. By default it then finishes on
  the scheduler threads, and the loop writes its responses when it returns.
  `MARCH_HTTP_HANDLER_RESUME=loop` resumes it on the loop thread instead, and
  `MARCH_HTTP_INLINE_HANDLERS=1` restores the old inline calls. Response order, pipelining,
  keep-alive, the WebSocket hand-off, TLS, deadlines and the 413 path are unchanged. On a loaded
  macOS machine, a 10 ms `sleep_ms` route at 16 connections went from about 100 to about 1,480
  requests/s, and a one-query route at 32 connections from about 1.5–2.4k to 5.3–5.8k.

- **`Socket.recv_exact` makes one syscall per call instead of five when the bytes are already
  buffered, and socket reads and writes no longer mask the preemption signal.** The non-blocking
  (`MSG_DONTWAIT`) recv/send/sendmsg calls behind `Socket.recv`, `recv_exact`, `write` and the
  WebSocket paths dropped the two `pthread_sigmask` calls around them: they cannot block, so none
  of `march_preempt.h`'s reasons for the mask applies (connect, socket and getaddrinfo keep it).
  `recv_exact`/`recv` no longer call `getsockopt(SO_RCVTIMEO)` on every read: a per-fd bit set by
  `tcp_set_recv_timeout` says whether a timeout may exist, so a socket that never had one skips it
  (and a stale bit costs only that getsockopt, never a wrong deadline). `recv_exact` reads first
  and parks only on `EAGAIN`, skipping the zero-timeout poll when the bytes are already there.
  Where `MSG_NOSIGNAL` is missing (older macOS SDKs), `SO_NOSIGPIPE` is set once per socket when it
  is created or accepted instead of on every write. On macOS, reading a 4-message Postgres-shaped
  reply went from ~47 syscalls to ~15, and 160k buffered `recv_exact` calls take 76 ms instead of
  ~280 ms.
- **`~H` templates render about 2.4× faster in compiled code.** Each template now becomes one
  runtime call (`march_html_render`) that sizes every run of literal text and holes up front and
  writes it into a single String, instead of a leaf, cons cell and temporary String per part; a
  nested IOList hole is linked in, not copied. HTML/attribute escaping is a SIMD scan plus
  branchless table writes (NEON on arm64, SSE2 on x86-64), and a hole needing no escaping is shared
  rather than copied. `IOList.to_string` is native too and takes ownership of the tree, freeing it
  iteratively, so 100k-deep `append` chains still flatten without overflowing the stack. Output is
  byte-for-byte unchanged and the interpreter and JS backends are untouched. In a Bastion app, a
  50-row escaped fortunes page fell from 36.7 to 15.4 µs of server CPU per request (macOS arm64,
  one core, `wrk` pipelined ×16).

- **`forge deploy --plan` treats a new function as a hot patch.** A new slot function with no
  slotted caller no longer forces a restart (its `added:` line reads `registered at deploy`;
  an added function without a dispatch slot is listed apart, as shipping inside its callers);
  `--no-new-slots`, or a manifest old enough to deploy without ACTIVATE7, keeps the old rule. A build that activates more than one batch (256
  functions) is planned as a restart, with the reason.
- **Hot-reload ABI 6: a patch image re-resolves its slot ids by name on request.** A
  `--compile-so --hot-reload` image now exports `__march_hcr_resolve` and reads its slot-id
  cells atomically, the groundwork for registering a new function's dispatch slot at deploy.
  Nodes need one restart on a base built by this toolchain before they accept its hot patches;
  forge's preflight refuses the deploy with that advice until then.
- **`role R needs ...` is enforced for a role bound in a topology file.** A body named in
  `[roles]` (`"Order.Stock" = { body = "Work.stock" }`) that reached a capability outside its
  role's grant passed `--check`; only a body passed to a runner by hand was checked. It is now
  `role_grant_exceeded`, reported at the body function, and `--dump-role-authority` and the
  hot-deploy manifest list these roles. What the pool's `start` hook does still counts against
  the pool. A role bound to an actor is not checked yet.
- **Vault table names starting with `__march.` are reserved for the standard library.** A
  program that used such a name for its own table must rename it.

### Documentation

- Added runnable standard-library examples with checked output, including collection
  pipelines, file and CSV processing, HTTP handler tests, deterministic random draws,
  streaming JSON, property testing, and linear collections.

- **Hot code reload: new functions, and what still needs a restart.** `docs/hot-code-reload.md`
  gains "Functions new since the last restart" and "What still needs a restart", and its limitations
  list now covers private copies in earlier images, one-host pools, and `--no-new-slots` on the
  cluster backend.

### Fixed

- **Actor-qualified message constructors in renamed actors.** `Box.Poke(1)` (and `A.Box.Poke(1)`) now resolves when the actor `Box` was renamed to keep same-named nested actors apart, or because it is a standard-library actor. Before, it failed with "I don't know a constructor called `Box.Poke`"; in the standard library that error was hidden, so the REPL's whole-program capability check stopped early and accepted a module whose scoped file handle escaped its callback.
- **`ChannelSocket` (compiled):** a single client frame no longer kills a server that mounts `ChannelSocket.plug_for`. A Phoenix heartbeat, a `phx_join`, any event after a join, or a disconnect after a join ended the whole process with SIGSEGV, because replies were cast to pid 0; interpreted, the connection dropped with a runtime error. The socket loop now writes its replies on the WebSocket itself. The heartbeat it answers is the one Phoenix sends (`heartbeat` on topic `phoenix`, not `phx_heartbeat`), and an event on a topic that is not joined gets a `phx_reply` with status `error` where it got `phx_error`. No channel process is started yet, so every `phx_join` is answered with an error reply.
- **`ChannelSocket` (compiled):** a single client frame no longer kills a server that mounts `ChannelSocket.plug_for`. A heartbeat, a join, any event after a join, or a disconnect after a join ended the whole process with SIGSEGV, because replies were cast to pid 0; interpreted, the connection dropped with a runtime error. The socket loop now writes its replies on the WebSocket itself. The heartbeat it answers is the one Phoenix sends (`heartbeat` on topic `phoenix`, not `phx_heartbeat`), and an event on a topic that is not joined gets a `phx_reply` with status `error` where it got `phx_error`.
- **HTTP HEAD responses.** The native and interpreted servers omit the body
  and automatic Content-Length for HEAD. An explicit Content-Length from the
  handler can describe the corresponding GET representation.
- **`--refine-audit`:** a lemma whose theorem calls a function of another module (`{Unit | Option.is_some(checked_div(a, b)) == (b != 0)}`) is no longer listed as an unenforced refinement. The audit compared the predicate text before and after desugaring, and a qualified call printed as `<predicate>` before.
- **Lemmas:** two `let` quirks in lemma bodies. A `let` in one `match` arm that reuses the name of another arm's pattern variable no longer makes a recursive lemma `invalid_lemma` (L4). An `assert` that names a `let` bound to a constructor value (`let a = AMsg(f, t)`) now proves like the same assert with the constructor written inline.
- **Termination checking:** a top-level function that shares its name with an interface method the stdlib calls (a user `fn show(s : Set(Int))` that calls `to_string`) is no longer reported as a recursive unit. The call graph resolved the stdlib's own bare `show(h)` to the user's function.
- **Refinements:** a `@[measure]` that returns `Set(String)` and collects a `String` constructor field is now usable in contracts. Its element sort was the opaque `Elem` while the field is a String, so the measure got no axioms; and a constructor argument with a String field (`Ent("a", Done)`) did not reflect at a call site. `member("a", names(Ent("a", Done)))` now proves, and the same call with `"b"` is reported as violated.
- **`derive Json` and `derive Hash`:** a function of yours named `float_to_int`, `int_wrapping_add` or `int_wrapping_mul` is no longer called by the derived code (a decoded `Int` field came back as that function's result, and record hashes used it to mix).
- **JS target:** `to_string` of a value whose type has two or more parameters prints a whole-number Float field as a Float (`Pair(1, 2.)`), as native does; it printed `Pair(1, 2)`.
- **Interfaces (compiled):** a default method whose body is not a plain lambda (a `match` or `if` that picks one) no longer crashes when called. Such a body now runs on each call, compiled and interpreted; the interpreter used to run it once.
- **REPL:** in `march repl FILE` (the JIT), calling an interface method whose `impl` is in FILE now works. It failed with `Llvm_calls.Unknown_callee`; the interpreter REPL was already right.
- **`forge` cluster releases:** the "not registered" note no longer lists thousands of stdlib functions on the control-plane path. Without a prior manifest it counts only functions that could have a slot, and it prints at most 20 names plus a count of the rest.
- **Hot reload:** adding a line above a `restrict` block no longer changes the hot-reload hash of its function, so `forge deploy hot` no longer redeploys a function that only moved.
- **Tasks (compiled):** `task_cancel_by_id` on a task that has not started yet, or is still running, now completes it as cancelled (`Task.await` answers `Err("cancelled")`); before, the task ran and answered `Ok`. A cancel after the task completed now does nothing, in compiled code and the interpreter (it used to turn a finished `Ok` into `Err`).
- **JS target:** `to_string` of an atom now compiles and prints like the interpreter (`:ok`, `a(1, "x")`), and `==` on payload atoms compares them by value (`:a(1) == :a(1)` was `false`).
- **`--jit` and the REPL:** the cached stdlib prelude is now keyed on the runtime library it links against. After a runtime-only change, a warm cache used to load the old prelude next to the new runtime, so two copies of the runtime state ran in one process.
- **REPL:** `march repl FILE` now loads functions that call each other. Before, each was checked alone and reported unbound, so neither could be called. They load together as one module, imported, in both the JIT and the interpreter.
`Gen.frequency` now shrinks a failing case toward its first alternative with a positive weight, like `Gen.one_of`. Values drawn for a given seed change.
`march --check` and `march test` accept the stdlib's own test files under `test/stdlib/` that call internal stdlib functions; a `test/stdlib/` directory anywhere else is still user code.
Hot reload: a patch's `__march_hcr_sigs` line whose hash is not 64 hex digits no longer declares a slot; the runtime now agrees with forge, which already refused it.
- **`String.codepoint_count` gives the same answer on the JS target.** The JS runtime counted
  grapheme clusters (`"e"` plus a combining accent was 1) while the interpreter and native code
  counted codepoints (2), which is what `codepoint_count` and its legacy alias `grapheme_count`
  document. JS now counts codepoints too.
- **`Regex.matches_opts` honours `multiline`.** The option was accepted and ignored, so `^`
  and `$` always anchored to the whole string. With `multiline: true`, `^` now also matches
  right after a newline and `$` right before one.
- **`OrderedMap.filter` keeps the AVL balance.** It joined the two filtered subtrees with a
  single rotation, which only repairs a height difference of 2, so a filter that kept a few keys
  on one side and many on the other could leave the tree far out of balance (lookups stayed
  correct, but the O(log n) depth bound was lost). It now uses a real AVL join.
- **`HttpClient.with_retry` now waits `backoff_ms` between retries.** The value was stored but
  never used, so every retry ran at once. `run` (and every verb built on it) and `with_connection`
  now sleep `backoff_ms` before each retry; 0 still retries at once. The public helpers
  `transport_with_retry`, `transport_keepalive`, `reconnect_and_retry` and `run_on`, which take
  no client, keep retrying at once.
- **`Enum.flat_map` is linear in its output.** It appended each result onto the whole
  accumulator, so 2,000 inputs took 9.3 s interpreted. It now builds the list reversed and
  reverses once; 8,000 inputs take under 0.2 s.
- **`Decimal.div` returns scale `precision`, like `div_round`, and `Decimal.parse` reports bad
  input.** `div(a, b, p)` returned scale `scale(a) + p` while `div_round(a, b, p)` returned `p`, so
  swapping one for the other changed the number of digits (`"1.00" / 3` at 2 gave `0.3333`; now
  `0.33`). New `Decimal.parse(s) : Option(Decimal)` returns `None` for `"12x"`, `""` or `"1.2.3"`,
  where `from_string` gives a silent zero.
- **`Membership.merge` is commutative on exact ties.** Two views holding the same node at the
  same creation, incarnation and status but a different `name` or `addr` merged to different
  results depending on order. The order now breaks such ties by the larger `addr`, then the larger
  `name`, so `merge(a, b) == merge(b, a)`.
- **`Stats.std_dev_safe([x])` is `Ok(0.0)`, like `variance_safe([x])`.** The two `_safe`
  functions disagreed on a one-element list (`Ok(0.0)` against `Err`). They now agree with each
  other and with the unsafe `variance`/`std_dev`, which return `0.0`. An empty list is still `Err`.
- **`Logger.format_text` and `format_logfmt` print an atom field once-coloned.** An atom field
  came out as `status=::ok`, because the formatter added a colon that `to_string` of an atom
  already prints. It is now `status=:ok`, matching `format_json`.
- **A call with too few arguments inside a nested module is a compile-time error.** In
  `mod Outer do mod Inner do ... end end`, calling a function of `Inner` from `Inner` with
  fewer (or more) arguments than it declares typechecked as a partial application, which
  March does not have: the program then failed at run time (`arity mismatch` interpreted,
  garbage arguments compiled), or the check reported unrelated type mismatches. It is now
  an `[arity_mismatch]` error ("Function `f` expects 4 arguments, but got 2."), as it
  already was at a file's top level.
- **A nested module named like a stdlib module can call its own private functions.** Inside
  `mod Parser do ... end` (nested in another module), calling one of its own `pfn`s reported
  "Module `Parser` does not export `a`", because the name was looked up in the standard
  library's `Parser`. It now resolves to the module's own function, as it already did for
  public functions and for module names the stdlib does not use.
- **A function's `needs` bound sees calls written through `import` or `alias`.** After `import Shout`, `fn quiet() needs () do log("x") end` was accepted although `Shout.log` prints; so was `S.log("x")` after `alias Shout, as: S`. Both are now `cap_bound`, as `Shout.log("x")` already was, and the module ceiling, `restrict` reach and `main`'s grant check count such calls too.
- **A nested module's name scope is judged against its nearest enclosing module.** `Outer` with `needs IO.Registry(prefix("w."))`, `Mid` with `prefix("w.x.")` and `In` with `prefix("w.")` was accepted, letting `In` register names outside `Mid`'s scope; it is now `cap_scope_violation`.
- **`no_redirects(w)` no longer gets a quoting fix.** The `prefix(w)` → `prefix("w")` fix was offered for any option with a name argument; it is now offered only for `prefix`, and other options say they take no value.
- **`Json.parse` no longer crashes a debug build on deep invalid input.** For a document the
  native fast path refuses, compiled code runs the March parser to word the error, and that
  parser recursed once per level. Unoptimized frames are larger, so a debug build
  (`--opt 0`, e.g. `forge build` without `--release`) on a green thread overflowed its stack
  on an invalid body nested about 500 levels deep, under the 512 limit meant to stop exactly
  that; one request could take a dev server down. The parser now keeps open arrays and
  objects on an explicit stack, so it uses no stack per level in any build mode or backend.
  `Err` messages are unchanged.
- **Freeing a deeply nested value no longer overflows the stack.** A compiled drop function
  released every child but the last with an ordinary call, so freeing a value nested through
  such a child (a JSON document `[[[...]]]`, a tree's left subtree, a record holding a list of
  its own type) took one C frame per level: about 5,000 levels crashed a debug build and
  20,000 a release build, whatever built the value. Types whose drop can nest now get a
  depth-taking drop (`__dropd$T`) that hands the rest of the value to a per-green-thread queue
  in the runtime (`march_drop_nested`) past 128 levels. Lists, and every type whose only
  self-reference is released last, are unchanged. Parsing and freeing a 13 KB JSON body costs
  about 3% more.
- **`Toml.parse` and `Yaml.parse` no longer overflow a debug build's stack below their
  nesting limit.** TOML arrays and inline tables, and YAML flow and block collections, were
  parsed by recursing once per level. With `--opt 0`'s larger frames a green thread ran out of
  stack before the 512-level limit: TOML arrays crashed at 511 levels, YAML block mappings at
  about 250. The open collections are now kept in a list, so parsing them uses no stack per
  level in any build mode. Results and error messages are unchanged.
- **The interpreter's HTTP server closes a WebSocket when its handler returns.** A task or a later request that kept the socket got through to the descriptor, and once the next connection reused that number its frames went to the wrong client. Now, as in compiled servers, a kept socket's `send_frame` does nothing and `recv` returns `Close(1001, "going away")`.
- **A fragmented WebSocket message arrives whole.** `WebSocket.recv` used to return the first fragment and then `Close(1002, "unknown opcode")` for the next. It now joins a message sent as several frames (RFC 6455 continuation frames) into one `TextFrame` or `BinaryFrame`, compiled and interpreted.
- **`HttpServer.spawn_n(server, n)` stops after `n` requests when compiled.** It used to serve forever, so `wait_for` hung. It also frees each request's result now (it leaked about 12 objects a request), and returns only once the child has bound the port; a child that cannot bind gives the handle `-1`.
- **A hosting actor gives back its session's epoch hold when the session closes.** `SessionNode`'s `close` read the party's tables after marking the endpoint done, and the session runner could tear the party down in between; the release was then skipped, so the host stayed on its old code epoch after a hot deploy until the hard drain deadline. It now decides whether the endpoint is hosted first.
- Refinement checking: a constructor passed to a function whose contract is about that argument (`wrap(NBranch(bm, Cons(n1, Cons(n2, Nil))), acc)`) keeps the callee's contract when one of its `Int` fields comes from a `let` of an unchecked call. Before, the whole contract was dropped and the caller's postcondition was `solver-undecided`. `Set` no longer needs its `wrap_pair` helper for this.
- Refinement checking: a call argument built with `!`, `&&` or `||`, or a constructor such as `Some(x)`, is now translated for the callee's precondition. `need_eq(x, Option.unwrap_or(Some(x), d))`, `need_b(Option.is_some(o), !Option.is_none(o))` and `need_oeq(Some(x), List.head_opt(Cons(x, xs)))` now prove; before they were skipped as `unreflectable-subject`, even when the same value bound by `let` proved.
- Refinement checking: a scalar return type that calls a reflected function only on the predicate side (`fn twice(n : Int) : {Int | _ == dbl(n)} do n + n end`) is now proved, and a wrong body is reported as a violation. Before, the contract was always skipped as `unreflectable-predicate`.
- `march repl FILE`: an `impl` in FILE of an interface a library module declares (`MARCH_LIB_PATH`) loads, and its default methods run in the interpreter REPL. It was `unknown_interface`, and its methods unbound.
- JS target: a builtin used as a function value (`List.map(xs, string_reverse)`, `let t = string_trim`) works instead of dying under node with `ReferenceError`. One with no JS implementation now fails the compile, as a direct call of it does.
- JS target: `Logger` works. Any program that logged was refused ("builtin `logger_dispatch` has no JavaScript-target implementation"); the field stack (`with_scope`, `with_fields`, `field_count`), levels, per-module levels and appenders now run under node and print what the interpreter and native binaries print.
- `march test`: a stdlib doctest no longer sees the test file's imports. A test file with `import Json` made the Simd doctest `to_string(Simd.make_i32x4(...))` reach `Json.to_string` and fail.
- `march caps` counts capabilities a package reaches through stdlib wrappers: a helper that calls `Socket.connect` now reports `IO.NetConnect`. It used to under-report the record `forge audit` reads.
- `MARCH_STRING_STATS=1` now counts string frees in compiled programs. It reported `frees 0`, so `peak_live_bytes` was really the total ever allocated (39.8 MB for `bench/string_split_fold`, now 0.8 MB).
- A call of a standard-library-internal function now says where to go instead: `@[stdlib_internal("use the handle API in `Socket`")]` adds that hint to the "is internal to the standard library" error. The socket, HTTP server and cluster internals carry one.
- **`scripts/affected.sh` maps the dispatch and hot-reload C tests.** A change to
  `runtime/march_dispatch.*`, `march_reload.*`, `march_hcr_identity.*` or their C tests used
  to select every suite, including the hour-long refinecheck. It now selects the new
  `@test/runtest-hcr-runtime` alias (and forge's tests, which use `hcr_stub.so`).
- **`scripts/gc-trace-report.py` reports fewer false leaks.** A cell the runtime raised to the
  immortal reference count before any `immortal` event was traced is now counted as immortal,
  not live. A multi-threaded program's trace is out of order on disk, so when one thread freed
  an address and another reused it, the old object showed as live. An address that was freed as
  many times as it was allocated is no longer reported. Real leaks still exit 1.
- **`march --check-json` reports allocation-contract errors.** A `cap no_alloc` or
  `@[no_alloc]` violation, which `--check` rejects, was missing from `--check-json`, so
  `forge fix` and editors saw the program as clean. `--check-json` now prints those diagnostics.
- **`march --check --disable-pass P` runs the check.** A clean `--check` of a file used to
  answer a later `--check --disable-pass P` of the same file from the cache, so the second
  run printed nothing and ran nothing. The disabled passes are now part of the `--check`
  cache key, as they already were for `--compile`.
- **`SwimDriver.dispatch` sends full-member gossip.** It sent a `Gossip` as the old tag-3
  frame, which drops the member's creation. The receiver rebuilt it at creation 0, so a
  Suspect or Dead about a restarted node was ignored. `dispatch` now writes the same
  MEMBER_GOSSIP frames as `action_frames`. `dispatch_with_load` sends that frame and then the
  load frame.
- **`ShellRender.string` and `ShellRender.raw` print the same "n more chars" on every backend.**
  The cut counted codepoints, but the remainder came from `string_grapheme_count`, which
  counts graphemes on the JavaScript target. For text with combining marks, flags or CRLF, JS
  printed a different, smaller number. The remainder is now the number of codepoints cut off.
- **New `DistLink.find_by_target(tbl, node_id, pid)`.** `find_by_target_pid` ignores the
  node, but pid numbers are per node, so with a pid 7 on two nodes it could return the wrong
  monitor. The new lookup also compares the node. The module header no longer describes
  `monitor`/`demonitor` functions that the module doesn't have.
- **`Swim.end_period` no longer re-suspects a Dead member.** When an unacked probe's target
  was already Dead, it gossiped a Suspect for it and armed a suspect timer that later
  gossiped Dead again. A target that is already Suspect or Dead is now left alone, as
  `Swim.suspect_member` already did.
- **`Plot.bar_series` and `Plot.quick_bar` draw their labels.** The label strings were
  ignored, and the x axis showed 0, 1, 2. Each bar's label is now drawn under it in place of
  the numeric ticks. `Plot.Series` has a new `categories : List(String)` field (`Nil` for a
  numeric axis), so a `Series` record written out by hand needs `categories: Nil` added.
- **New `Presence.untrack_with_state` and `Presence.leave_diff_after`.** `Presence.untrack`
  always broadcasts a leave, so a user who closed one of two devices was shown as gone to
  everyone. `untrack_with_state(pst, sock, key, pid, meta_json)` removes that connection from
  the state and announces the leave only when the user's last connection goes.
  `leave_diff_after` is the pure decision it uses. `untrack` itself is unchanged.
- **`PubSub.subscribe_state` no longer adds a pid twice.** Subscribing a pid that is already
  subscribed to the topic now changes nothing. Before, it added a second entry, so after a
  rejoin each broadcast was delivered twice and it took two `unsubscribe_state` calls to remove
  the pid.
- **`Yaml.parse` reads quoted mapping keys.** `Yaml.to_string` quotes a key such as `true`,
  `12` or `a: b` (`"true": 1`), but `parse` read that line as a quoted string and dropped the
  rest of the document. Quoted keys, single or double, now work in block mappings, including
  as the first key of a sequence item.
- **`Xml.parse` keeps a text run's leading whitespace.** It used to strip the leading
  whitespace of a text run and keep the trailing whitespace, so `<a>x <b>y</b> z</a>` lost the
  space before `z`. Text is now kept exactly. Whitespace-only text between tags is still
  dropped. Code that relied on the old trim may need a `String.trim`.
- **`Sort.timsort_by` is fast on descending input again.** A strictly descending stretch is
  now read as one run and reversed, instead of being split into one-element runs and
  insertion-sorted. On a reversed 20,000-element list, compiled, this is about 4x faster.
  Equal elements keep their order.
- **`DateTime.format` reads `%%` as a literal `%`.** `%%` used to be copied through as
  `%%`, and `%%Y` became `%2024`, so the text `%Y` could not be written at all.
- **`Http.parse_url` refuses every negative port.** Only `:-1` was refused with
  `InvalidPort`; `:-5` came back as a request with port -5. Ports above 65535 are still not
  range-checked, as documented.
- **`Range.size`, `Range.contains` and `Range.is_empty` name a zero step.** A range record
  with `step: 0` used to stop the program with a bare `division by zero` or `modulo by zero`;
  it now panics with `Range.size: step must be non-zero` (and the same for the other two),
  as `Range.to_list` and `Range.each` already did.
- **Two `extern` functions bound to the same C symbol now compile.** Binding one C
  function under two March names, or as both a plain and a `blocking` extern, declared the
  symbol twice and the program failed to compile ("invalid redefinition of function"),
  natively and under `--jit`. The interpreter already ran it.
- **`march --jit` runs a program that calls its own `extern` functions.** With
  `--ffi-c`, the first call was an internal compiler error ("`id_raw` ... is not a function
  in scope and not a runtime builtin"), and the C shim was never built or loaded; the same
  file ran with `--compile` and in the interpreter.
- **`==` in the interpreter no longer runs another type's `Eq` when two types share a
  constructor name.** With `mod A do type T = Wrap(Int) end` and `mod B do type U =
  Wrap(Int, Int) end`, both deriving `Eq`, comparing `A.Wrap` values ran `B.U`'s `eq` and
  panicked (or answered `false`). The value's arity now picks the type. Likewise a type with
  no `Eq` impl no longer borrows a same-named type's (`JsonStream.Event` compared `false` once
  `SwimDriver.Event` derived `Eq`). Compiled code was not affected.
- **`@[remote]` on an actor that also has an `@invariant` is kept.** Written after
  `@invariant(...)`, the `@[remote]` attribute was dropped by the parser, so the actor got no
  remote dispatch.
- **`march fmt` formats four more shapes it used to refuse.** Its output did not parse for a
  two-argument `Bool[p]` callback with a `needs` set (`pred : k -> v -> Bool[p] needs c`, in
  `stdlib/map.march`), a scoped capability inside a type (`needs IO.FileRead("/srv/")` lost its
  quotes), an `app` with `on_start`/`on_stop` (printed after the body), and a constructor
  pattern in `let` (`let (Pair(a, b)) = p` lost its parentheses). It now formats every
  `.march` file in the repository that parses.
- **`march fmt` keeps everything in an actor declaration.** It printed only `state`, `init`,
  handlers and `on_stop`, so it refused (or, before the round-trip check, silently deleted) a
  `supervise` block, `mailbox N policy`, `@invariant`, `@compat`, `@[remote]` and
  `@[stdlib_internal]`, and an empty `state {}`. All of them now print.
- **Compiled `to_string` of a recursive record.** A record type that contains itself
  (`type Node = { v : Float, kids : List(Node) }`, or through an `Option`) printed its inner
  records as `#<tag:0>` from a compiled binary. It now prints them as the interpreter does.
- **The TUI REPL reports a function it failed to compile.** It printed `val f = <fn>` and
  the failure only showed at the first call. It now prints the `jit error`, as the line REPL
  does, and leaves `f` undefined.
- **`DataFrame` rough edges.** `from_rows`, `from_rows_widen` and `from_json_string` match
  later rows to columns by name, not position, so fields in another order no longer land in
  the wrong column. `window` with a negative `Lag`/`Lead` shift goes the other way instead of
  panicking. `compare_values` orders mixed kinds (Null < Bool < number < String) instead of
  returning 1 both ways.
- **A failed `forge deps` keeps `forge.lock`.** When one dependency failed to fetch (for
  example, the registry was unreachable), `forge deps` still rewrote the lockfile from the
  ones it had fetched, dropping the rest and the toolchain pin. It now leaves the lockfile
  as it was and says so.
- **`WorkDispatch` routing.** `pick_dispatch_target` now picks the fresh node with the most
  spare capacity, not the better of the first and last; `pick_two` wraps a negative index
  instead of returning `None`; and `dispatch_affine` runs the call locally after a
  `DeadlineExceeded` instead of retrying a peer with an already-expired deadline.
- **`Seq.each` takes a callback of any result type, and `Flow.run` works.** `Seq.each` used
  the callback's result as its accumulator, so the callback had to return an Atom; a
  `println` callback was a type error, and so was every call of `Flow.run`.
- **`march check` and the editor report import errors.** An unresolved import, and under a
  dependency grants file a module defined twice (`dep_module_conflict`), failed
  `march --check` and a build but passed `march check FILE` silently; the language server
  showed nothing either. Both now report them, and `march-lsp` loads the grants file
  `MARCH_DEP_GRANTS` names, as the compiler does.
- **`BigInt.div` and `BigInt.mod_` accept any divisor.** A divisor of 10000 or more panicked
  with "multi-limb divisor not yet supported" (and a message that named the wrong bound).
  Both now do long division for divisors of any size.
- **An entry-module `let` used only through another `let` compiles.** With
  `let names = …` and `let label = String.join(names, ",")`, a function that used only
  `label` failed with `clang failed`: `names` was not bound in it. A function now gets every
  earlier `let` its lets' initialisers need.
- **`march --jit` runs a program with a function named like an interface method.** A user `fn show(r : Result(a, String))` crashed the JIT with SIGSEGV, and a generic `fn show(x)` returned the wrong value. `--jit` now renames such functions as the native build does.
- **A module-level `let` can use a sibling in the same module.** `let k = make(10)` beside `fn make` failed interpreted with "unbound variable: Cst.make", and `let inc2 = compose(inc, inc)` beside sibling `let`s was rejected with "Unknown module `Cst`".
- **`Crypto.verify_password` accepts a stored hash whose digest is uppercase.** It compared the digest as lowercase hex, so a hash uppercased by another tool or a database collation never verified.
- **`DateTime.parse` rejects input after the seconds field.** `"2024-01-15 10:30:45+05:00"` returned 10:30:45 UTC and dropped the offset; it is now an `Err`, like trailing input after a date.
- **`DateTime.fixed_zone_hours` and `fixed_zone_hm` check the ±14 h range**, as `fixed_zone` does. `fixed_zone_hours(1000)` built `+1000:00`.
- **`DateTime.parse_offset` keeps the sign of an offset under one hour.** `-00:30` came back as +00:30.
- **`Random.range` with `hi < lo` panics with a message.** It divided by zero, or returned a value outside the interval.
- **`ChannelServer.select_shard([])` panics with a message** instead of "modulo by zero".
- **A tuple or record bound by `let` is checked when it is passed to a refined parameter.** `let q = (x, 0)` then `need(x, q)` was skipped as unverifiable, while `need(x, (x, 0))` was proved. The checker now reads `q` as the literal, so the call is proved, or reported when the value is wrong.
- **The REPL reports a missing interface impl on the input that needs it.** `{a: 1} == {a: 1}` printed `= true`. The interpreter REPL then failed the next input with that error, and the native REPL never reported it. Both now print the error for the `==` line.
- **A record that refers to itself now works beside another type of the same name.** In
  `mod T do type Node = { next : Option(Node), v : Int } end` with a different `Node` in the
  enclosing module, `n.next`'s value lost its fields there ("This record does not have a
  field called `v`"); with a variant of the record's name in another module, the field was
  "not a record". The self-reference now always means its own record.

- **A refined protocol payload is now checked.** With `Client -> Server : {Int | _ > 0}`
  in a protocol, `Chan.send(c, 0)` is a refinement violation, like passing 0 to a function
  that needs a positive `Int`; a value received with `Chan.recv` carries the refinement as a
  fact. The same holds for `MPST.send` / `MPST.recv`. Before, the payload's refinement
  obliged nobody and `cap verified` accepted the send.
- **A path scope now holds at the system call in compiled code (native and `--jit`).**
  `File`/`Dir` operations checked a scoped path and then opened it by name, so a symbolic
  link swapped in between (by another process or another green thread) led the operation out
  of the scope. Under a path scope the operation now acts on the path the scope admitted,
  reached without following any link, and a swapped link makes it fail with
  `PermissionDenied`. Deleting, renaming or removing a link acts on the link itself, and its
  directory must be inside the scope. Unscoped programs are unchanged. The interpreter and
  `--target js` are not covered yet.
- **`Json.parse` no longer crashes the process on deeply nested input.** The parser recursed
  once per level with no limit, so a document of about 10,000 `[` (10 KB, e.g. an HTTP request
  body) overflowed the stack and killed the whole program with SIGBUS. Arrays and objects may
  now nest 512 levels deep, the same default as `JsonStream`; deeper input returns
  `Err("nesting deeper than 512 levels")`. The new `Json.parse_with_max_depth(s, n)` takes
  another limit.
- **`File.read_line` returns a long line whole, and strips `\r\n` in both modes.** A
  compiled program read through a fixed 4 KB buffer, so a longer line came back in
  pieces and a line of exactly 4095 bytes was followed by an empty one that is not in
  the file. `File.with_lines` and `File.each_line` read the same way and are fixed too.
  The interpreter kept the `\r` of a `\r\n` terminator that a compiled program removed;
  it now removes it as well.
- **Compiled `Process.read_line` returns a long line whole.** It read into a fixed 4 KB
  buffer, so a line over 4095 bytes came back as several lines, none marked as cut. Lines
  of any length now come back intact, as they already did in the interpreter.
- **A WebSocket frame header can no longer make the server allocate memory it was never
  sent.** `WebSocket.recv` used to allocate the full size a frame's header claimed (up to
  16 MiB) before reading any of the payload, so twenty connections that each sent only a
  header made a compiled server allocate 320 MiB. A frame over 64 KiB now gets memory as its
  bytes arrive. The interpreter, which had no size limit at all, now refuses frames over
  16 MiB too. A control frame (Ping, Pong, Close) over 125 bytes or fragmented is refused, as
  RFC 6455 requires. Test: `test/test_ws_frame_limits.sh`.
- **A WebSocket frame that stops arriving partway no longer hangs its connection.** Once a
  frame's first byte is in, `WebSocket.recv` gives up after `MARCH_WS_FRAME_TIMEOUT_MS`
  (default 30000) without another byte and returns `Close(1001, "going away")`. A client
  that sent half a frame used to hold the handler forever: `WebSocket.select`'s timeout
  covers only the wait for a frame to begin. Compiled and interpreted.
- **`println` and `print` no longer drop output when a write is interrupted or stdout is
  non-blocking.** A compiled program wrote each line with one `write`/`writev` and ignored
  how much it wrote, so a signal during shutdown, or a full non-blocking pipe, cut lines off
  or lost them (65 of 400 lines arrived through a non-blocking pipe). They now finish every
  write.
- **Compiled `File.exists` is true for a directory.** It tested for a regular file only, so
  `File.exists("/tmp")` was `Ok(false)` compiled and `Ok(true)` interpreted. Both now
  answer true for any filesystem entry, as documented.
- **A compiled `Float` division by zero panics instead of exiting the process.** It printed
  its error and called `exit(1)`, so one `x / 0.0` ended a whole `march test` run (every
  later test skipped) and bypassed actor supervision. It now panics like `Int` division,
  with the same message. Dividing by zero still stops the program (it does not return
  infinity).
- **An extern that returns an `Int` outside 63 bits panics instead of wrapping.** A C
  `int64_t` outside -2^62..2^62-1 has no March `Int`; it used to wrap silently to a wrong
  value. Compiled and interpreted code now panic with ``extern `sym` returned <v>, outside
  Int's range`` for every extern shape: plain, passed as a function value, `blocking`, and a
  `raises` extern's `Ok` payload.
- **A request handler that panics no longer takes the compiled HTTP server down.** A
  panic in the pipeline (`panic`, a failed match, division by zero, ...) exited the whole
  process, dropping every other connection with it. The thread-pool and event-loop servers
  now run each request under a catcher: the request gets `500 Internal Server Error`, its
  connection is closed, a line `march: HTTP handler panicked (answered 500, connection
  closed): <message>` goes to stderr, and the server goes on. Whatever the handler had
  allocated before the panic leaks (about 0.5 KiB per panic in a load test of 8,700
  panics). A stack overflow is a signal, not a panic, and still ends the process. The
  interpreter's server already answered 500; its 500 now carries the same
  `Internal Server Error` body and closes the connection.
- **`Toml.parse` and `Yaml.parse` no longer crash the process on deeply nested input.** Both
  parsers recursed once per level with no limit, so 100,000 `[` (or TOML dotted-key segments, or
  YAML `{a: `) overflowed the stack and killed the whole program with SIGBUS. Every table, array,
  mapping and sequence now counts toward a 512-level limit, the same as `Json.parse`, and deeper
  input returns an error whose message is `nesting deeper than 512 levels`. In TOML the document's
  own table and each dotted-key or table-header segment count, so `a = [1]` is two levels deep.
- **A dependency's `let _ = ...` is checked against its grant at build time.** A
  module-level `let` that binds no name was skipped by the dependency-grant check, so a call it
  made beyond the package's grant was refused only when the program ran. The build now reports
  it, naming the `let` by its line.
- **`Enum.sort_by`, `Sort.sort`, `List.sort_by` and `DataFrame.sort_by` are stable.** Equal
  elements keep their input order whether the comparator is `<` or `<=`. Before, which ties
  were reordered depended on the list's length and the comparator. `Sort.sort` no longer uses
  the (unstable) comparison networks for small lists. Test: `test/stdlib/test_text_data_fixes.march`.
- **`Bytes.from_list` is about 14× faster, and a value outside 0..255 now panics the same
  way everywhere.** It is one native pass now (16 KiB: 661 → 46 µs compiled), which also
  speeds up every remote actor message (`Node.payload` calls it). A value outside 0..255
  used to raise an error in the interpreter, keep its low 8 bits when compiled and turn
  into several bytes under `--target js`; all three now panic with
  `Bytes.from_list: <value> is not a byte (0..255)`.
- **`Regex` fixes.** `case_insensitive` no longer turns `\D`, `\W`, `\S` into `\d`, `\w`, `\s`.
  `replace_all` and `split` with a pattern that matches the empty string (`x*`) keep every
  input character (`replace_all("x*", "-", "abc")` is `-a-b-c-`, not `----`). A `$` that is
  not the pattern's last character makes the pattern invalid instead of silently ending it
  there; write `\$` for a literal dollar sign.
- **`Bytes.decode_base64` rejects input after a padded group** (`"TQ==TWFu"`) instead of
  returning the first group and dropping the rest.
- **Refinements: an element refinement in a callback parameter's domain is checked.** With
  `g : (List({Int | _ < 5})) -> Int`, the call `g(ys)` filed no obligation at all, so
  `ys : List({Int | _ < 60})` was accepted even under `cap verified`. It is now checked as a
  call to a named function with that parameter type is: a violation here, and a recorded
  skip (an error under `cap verified`) when `ys` carries no element refinement.
- **Refinements: a named function of two or more parameters passed as a callback is checked.**
  `List.fold_left(ys, 1, dec2)` with `dec2(a : {Int | _ > 100}, x : Int)` filed no
  obligation, so `dec2`'s requirement was enforced nowhere, even under `cap verified`. The
  pass is now checked as a one-parameter callable's already was: it is a violation unless
  the expected function type's domains imply the function's own parameter refinements.
  A program that passed such a function to a generic combinator is now rejected; refine the
  combinator's function-type parameter, or drop the refinement. Inline lambdas are unchanged.
  At a type-variable domain the check assumes what every source of that variable gives:
  the agreed element refinement (`List.fold_left(pos, 1, g)` with `pos : List({Int | _ > 0})`),
  or, by induction, a refinement the initial value meets and the function's own proved
  return keeps (`List.fold_left(ys, 1, keep)` with `keep(a : {Int | _ > 0}, x) : {Int | _ > 0}`).
- **Refinements: a result contract proves by induction when an `if` comes before the `match`.**
  `if idx <= 0 do Cons(e, lst) else match lst do ... end end` with a set-measure contract was
  "solver-undecided", while the same function written `match` first proved. Both shapes now
  prove, and a wrong contract in either is still not proved.
- **Refinements: a list parameter's length promise reaches the function's own result contract.**
  `fn tail_len(n : Int, xs : {List(Int) | len(_) == n}) : {Int | _ == n}` (a `match` with
  `Nil -> 0` and `Cons(_, xt) -> 1 + tail_len(n - 1, xt)`) was "solver-undecided"; it now
  proves, and so does a hand-written length function against `{Int | _ == len(xs)}`. A
  `Nil` arm that cannot be reached (`xs : {List(Int) | len(_) > 0}`) is no longer reported
  as violating the result contract.
- **Refinements: a list parameter's length promise now meets a `match` arm's length fact.**
  With `xs : {List(Int) | len(_) == n}`, the call `need(n - 1, xt)` inside `Cons(_, xt) ->`
  was "solver-undecided" although `len(xt) == n - 1` follows; it now proves, and the wrong
  call `need(n, xt)` is reported as a violation with a counterexample. This unblocks
  recursive functions over length-indexed lists (`Vec(a, n)`).
- **Hot deploy: adding a function no longer marks unrelated functions as changed.** A
  function's reload hashes took in the typechecker's internal numbering of type variables
  and the source line of every `panic`, so one new function could make `forge deploy hot`
  redeploy dozens of others (about 45 in one project) and push a small edit past the
  256-function batch limit. Both are now left out of the hash. One effect: a function that
  is not redeployed reports the line its `panic` had when it was last deployed
  (`docs/hot-code-reload.md`, "Current limitations"). The first deploy built with this
  compiler sees many hashes change once.
- **`Channel.parse` reads any valid frame.** It now uses the JSON parser, so a
  field with an escaped quote survives `parse(serialize(m))`, `"join_ref":null` (sent on
  heartbeats) is read as `""`, and whitespace or a different field order no longer gives
  `None`. The payload is still returned as the text it was written with.
- **`Js.Dom.unlisten` removes the listener.** It was a silent no-op, so handlers piled up.
  As in the DOM, `Js.Dom.listen` with the same closure value on the same element and event
  twice now adds one listener, not two.
- **`DataFrame` CSV and null fixes.** `from_csv_string` reads quoted cells (commas, newlines,
  `""`), so it reads back what `to_csv_string` writes. An empty CSV cell, a JSON `null` and a
  `NullVal` from `with_column`, `group_by` or a join stay null instead of becoming `0`, `0.0`,
  `false` or `""`. `outer_join` keeps the key of a row found only in the right frame.
- **Compiled `Csv` honours `:simple` mode.** A compiled program parsed RFC 4180 quotes even in
  `:simple` mode, where `"` is an ordinary character; it now reads files as the interpreter
  does. Test: `test/native/csv_simple_mode.march`.
- **`HttpClient.step_basic_auth` base64-encodes the credentials.** It sent
  `Authorization: Basic user:pass` in plain text, which RFC 7617 servers reject; it now
  sends `Basic ` plus the base64 of `user:pass`.
- **`HttpClient` keeps the method and body on a 307 or 308 redirect.** Every redirect was
  re-issued as a body-less GET, so a redirected POST or PUT reached its target as a GET.
  301, 302 and 303 are still followed with a GET.
- **`HttpClient.TransportError` has `SchemeNotSupported`.** `with_connection` on an
  `https://` URL returns that error, but the type lacked it, so a match the checker
  accepted as total panicked at run time. Such a match is now reported as non-exhaustive.
- **`Http.parse_url` ends the host at `?` and drops the fragment.** `http://h?x=1` had host
  `h?x=1` and no query (`http://h:80?x=1` was rejected as an invalid port); it now has host
  `h`, path `/` and query `x=1`. A `#fragment` is no longer kept in the host, path or query.
- **`Json.to_string` and `Logger.format_json` write NaN and the infinities as `null`.** They
  wrote `nan`, `inf` and `-inf`, which are not JSON, so `Json.parse` (or any JSON reader)
  rejected the whole document or log line. New `Json.number_to_string` gives a number's JSON
  text, and `Json.escape_string` the body of a JSON string literal.
- **`Channel`, `Presence` and the forge notebook server escape every control byte in the JSON
  they write.** Their own escapers handled `\` and `"` (the notebook server also `\n`, `\r`,
  `\t`), so a topic, event, status, reason or presence key holding a newline or another
  control byte produced a frame that was not JSON. They now use `Json.escape_string`.
- **`Logger.format_logfmt` escapes backslashes, newlines, CRs and tabs, and quotes a value
  holding `=`.** A message or value ending in a backslash never closed its quotes, and a
  newline split the entry into two lines, so logged input could forge a log line.
- **`Toml.to_string` escapes strings.** A string holding `"`, a backslash or a newline was
  written raw, so `"k = " ++ Toml.to_string(v)` did not parse back to `v`.
- **`Msgpack.encode` writes each `Bin` element as a byte.** A value outside 0-255 went into
  the encoded byte list as is; it is now written as its low 8 bits.
- **`Yaml.to_string` output reads back with `Yaml.parse`.** A map inside a sequence was
  misindented and lost every key after its first; a sequence under a key was not indented and
  lost the key's value and every later key; `Yes`, `True`, `NULL` and the other spellings the
  parser knows were left unquoted and came back as booleans or null; a string holding a
  newline (or CR, or a leading indicator such as `- ` or `&`) was written bare; and a
  top-level sequence started with a newline. Test: `test/stdlib/test_serializer_escaping.march`.
- **CRDTs converge.** `CRDT.ORSet` keeps tombstones, so a removed element no
  longer comes back when merged with a replica that has not seen the remove
  (a concurrent add still wins), and merging a set with itself no longer grows
  its tag lists. `LWWRegister.merge` of two concurrent writes picks the same
  value in either order. `ORSet.equal` and `PNCounter.equal` compare contents,
  not just sizes and totals. `GCounter.add` ignores a negative amount.
- **`ConsistentHash.get` wraps to the lowest position**, not the highest, for a
  key past the last node; re-adding a node replaces its value instead of
  duplicating its virtual nodes.
- **`GlobalRegistry` resolves two registrations with equal clocks the same way
  in either merge order** (it kept whichever arrived first, so replicas could
  disagree forever).
- **`NodeQueue` on a dead or closed connection** gives the queued bytes back
  (`depth` drops to 0) and refuses later sends with `Err(NoConnection)` under
  every policy; `DropOld` no longer evicts frames on a dead connection.
  `NodeSend.cast_from`'s sender table is now bounded (the last 65536 seqs).
- **`DateTime.day_of_week` is 0..6 for dates before 1970**; **`Decimal.round`
  with negative places** keeps the magnitude (`round(1234.5, -2)` is `1200`);
  **`Gen.list_of_size`** shrinks keep the requested length; **`Plot`** tick
  labels keep their sign and round instead of truncating; **`Compress`**
  `accept_encoding`/`best_encoding` are case-insensitive and read `q=0.000`
  and `Q = 0` as refusals.
- **The REPL's default (JIT) engine handles `use` and generic functions typed at the prompt.**
  `use Foo.*` no longer swallows the next line, a name brought in by `use Foo.{f}` or
  `use Foo.*` can be called on later lines, and a generic function such as
  `fn idf(x) do x end` can be called at any type instead of failing with
  `no compiled body`.
- **A caught panic no longer leaks its message.** When `__try_call_val`, `__try_call` or
  `try_finally` caught a panic whose message was built at run time
  (`panic("boom " ++ int_to_string(i))`, `todo(...)`), or one of the runtime's own panics
  (division by zero, an overflow, a failed vault operation), the compiled program kept the
  message String forever: one object per caught panic, two through `try_finally`. Depot's
  `Pool.with_conn` and `Transaction.run` catch every callback panic this way. Test:
  `test/native/caught_panic_message_leak_probe.march`.
- **A record bound by a pattern and only read through its fields is no longer leaked.**
  `match (dims, scale) do ({ w: w }, s) -> w * s end`, or `Box({ rate: r }) -> ...` over a
  constructor wrapping a record, leaked the record once per call in compiled code.
- **A record handed over in one arm of a statement `match` and only read in another is no
  longer leaked.** When a `match` was followed by more code and one arm passed an owned
  parameter on while another only read its fields, the reading arm never released it in
  compiled code: one record, and everything it held, per call down that arm. This leaked in
  the in-process session transport's crash branch (`Session.ip_step`). A value of an erased
  generic type that was only read through its fields leaked the same way, once per
  `SessionNode` offer candidate. Test: `test/native/seq_case_param_drop_leak_probe.march`.
- **A closure or generic argument a function ignores is no longer leaked.** Calling a named
  function directly with a closure (or a value of a type variable) for a parameter its body
  never uses kept one reference per call in compiled code (`pfn need(xs, keep : Int -> Bool)
  do List.length(xs) end` leaked a closure per call). Test:
  `test/native/unused_owned_param_direct_call_leak_probe.march`.
- **`HttpClient.with_connection` honours the retry budget.** A reconnect used up two retries, so
  `with_retry(c, 0, _)` still retried once and `with_retry(c, 6, _)` made 5 attempts where
  `HttpClient.get` makes 7; it now makes `max_retries + 1` attempts. After a reconnect, a
  later request on the same `do_request` opens its own connection instead of failing on the
  closed one and spending a retry, and the replacement connection is closed after its request.
  Test: `test/native/http_keepalive_retry_count.march`.
- **`Tls.https_get` returns the whole response.** It read once, so a response longer than
  one TLS record (16 KiB) came back truncated with `Ok`. It now reads until the server
  closes the connection, up to 1 MiB (`TlsReadError` past that).
- **`ClusterConn.accept_split_auth` closes the sockets it rejects.** When a peer's first
  connection was not its control connection, or its second was not the same node's data
  connection, the acceptor returned `Err` but kept one or two authenticated sockets open for
  the life of the process. Test: `test/native/cluster_accept_split_mismatch_closes.march`.
- **A nested module's record no longer replaces the enclosing module's record of the same
  name.** After `mod B do type Info = { s : String } end`, a bare `Info` in the enclosing
  module meant B's record for the rest of that module, so its own `Info` values failed
  with "expected `Info` but got `Info`". The enclosing module's `Info` keeps its name;
  B's is `B.Info`.

- **`on_stop` no longer runs in the interpreter when the stop interrupts a handler
  blocked in `receive()`**, matching compiled code, which never ran it there. Such a
  handler is abandoned where it stands and the actor dies Normal without `on_stop`: the
  state that handler would have returned does not exist. Documented as rule 6 of
  `on_stop` in the actors chapter.

- **The interpreter no longer hangs when an actor handler sends and then blocks in
  `receive()`.** It retried a handler blocked in `receive()` from its start on every
  scheduler pass, so the `send` before the `receive()` ran again each time and the
  scheduler never went idle: `Actor.stop` on such an actor, and any later `Actor.call`,
  never finished. A blocked handler is now retried only once a new message has arrived,
  and the program prints what the compiled one prints.

- **A self-recursive function that hands itself a field of a value it owns now runs in
  constant space.** In `let (a2, _) = step(a)` followed by `go(n - 1, a2)`, `go`'s
  parameter was inferred borrowed, so `go` had to release the tuple after its recursive
  call: the call left tail position and every frame kept its tuple and array alive
  (168 MB for 10,000 steps of a 2,000-element `NativeFloatArr`; 4.5 MB now). Such a
  parameter is now owned, so the tuple is released before the call, which stays a tail
  call. A value derived from the function's own borrowed parameters (a list walk's tail)
  keeps the parameter borrowed, and the benchmarks' code is unchanged. Compiled code only.

- **`hash` works on `--target js`.** `hash` on an `Int`, `Float`, `String` or `Bool` had
  no JavaScript implementation, so any program using `Hamt` or another `Hash`-keyed
  structure failed to build for the browser. The JS target now runs the native algorithms
  exactly and folds the 62-bit result into its exact Int range (bits 53 and up XORed into
  the low 53). Native and interpreted hashes are unchanged; a JS hash equals them only
  below 2^53, which matters only if a hash is stored or sent between engines.

- **The `char_*` builtins read the first byte of their argument on every engine.** The
  interpreter used to stop with "expected single-char string" on an argument that was
  not exactly one byte (`"é"`, `"12"`, `""`) where compiled code answered, and
  `--target js` used code points and Unicode classes, so `char_to_int("é")` was 233
  there and 195 natively. Now `char_to_int("é")` is 195, `char_is_digit("12")` is true,
  `""` is in no class (`char_to_int("")` is 0, the case maps return `""`), and form feed
  and vertical tab count as whitespace, everywhere. On `--target js`, `char_is_alpha`,
  `char_is_uppercase`, `char_is_lowercase`, `char_to_uppercase` and `char_to_lowercase`
  now exist, and `char_from_int(n)` builds the byte `n & 0xFF` as the other engines do
  (it built the code point `n`, so Msgpack and HTTP percent-decoding read bytes above
  127 differently there).

- **`Bytes.from_list` with a value outside 0..255 now panics the same way on every
  engine.** It used to raise `byte_to_char: 256 out of range` when interpreted, keep the
  low 8 bits when compiled, and write several bytes per bad value on `--target js`. Its
  parameter is now `List({Int | _ >= 0 && _ <= 255})`, so a value the refinement checker
  can see is out of range (a literal `300`) is a compile error, and anything else out of
  range panics with `Bytes.from_list: N is not a byte (0..255)`. It is a contracted
  panic: `cap no_panic` code may call it where the range is proved.

- **A deploy client that hangs up mid-reply no longer kills the node.** The hot-reload
  server wrote its answers without guarding SIGPIPE, so a client that closed its
  connection with a request still queued (a probe that timed out, say) ended the whole
  process silently. Its writes now fail with `EPIPE` instead (`MSG_NOSIGNAL` on Linux,
  `SO_NOSIGPIPE` on macOS), as the HTTP, shell and observe listeners' already did.

- **forge stops when a dependency's grants can't be read.** If a dependency's own
  `forge.toml` could not be parsed, the grants it makes to its dependencies were dropped
  without a word, and its calls into them ran unlimited. That is now an error naming the
  manifest. A manifest that grants nothing is still tolerated as before.
- **`march repl FILE` can call the file's functions in the default (JIT) engine.**
  A top-level function of the preloaded file was loaded by the interpreter only, so calling
  it at the prompt failed with `Unknown_callee ... is not a function in scope`. Each one is
  now compiled as a function typed at the prompt is.
- **`Random.int` gives a fresh value on every call and allocates almost nothing.** It used to
  seed a new generator from the clock on each call, so calls inside one clock tick returned
  the same number, and each call cost about 32 allocations for the seeding and warm-up. It now
  draws from a new `random_int(lo, hi)` builtin: `arc4random` on macOS, `getrandom` on Linux, a
  self-seeded generator in the interpreter, and `Math.random` on the JS backend. Natively a call
  costs 1 allocation (its `Ok`) and runs about 5x faster. `hi < lo` returns `lo`, where it used
  to return a value outside the range. `Random.int` now checks `IO.Random` instead of
  `IO.Clock`, so a caller must declare `needs IO.Random`.
- **A function stored in a record field must take as many arguments as the field is called with.** A field typed `run : String -> Int -> String` accepted both `fn (s, n) -> …` and the curried `fn s -> fn n -> …`, because the two have the same type. But `ops.run("x", 1)` calls the stored closure with two arguments, so a curried one read garbage in native code (a segfault in a Bastion test stubbing Depot's `SqliteOps`) and printed nothing interpreted. The typechecker now records how each record field is called and rejects a lambda or named function of a different parameter count stored in it (by a record literal or `{ r with … }`), as `callback_arity_mismatch`, suggesting `fn (a, b) -> …` or, for a field applied one argument at a time, `fn a -> fn b -> …`. Fields called with mixed counts, or never called, are not checked. Tests: `test/errors/callback_arity_mismatch_2.march`, `_3.march`.

- **`run_until_idle()` no longer returns while a supervisor's delayed restart is about to run.** The timer service pops a due wake entry under its lock and wakes the parked proc after releasing it. A whole idle scan could fit in that gap: it saw the proc waiting with no timer entry and no activity, and reported idle. Compiled programs then read a killed child's pid before the supervisor replaced it, which made cap_conformance `restrict_actor_restricted_for_life` and `grant_actor_restricted_for_life` fail a few runs in 1000 under load. A popped wake now counts as pending until the proc is woken.
- **A `try_finally` re-raise can no longer swallow, or double, a crash report on another scheduler thread.** The "this re-raise was already reported" flag was process-wide, so a genuine unhandled panic on one thread could read the flag a re-raise on another had just set (its crash observers were never told), and that re-raise, finding the flag clear, could be reported a second time. The flag is now thread-local. Test: `test/native/diagnostics_reraise_concurrent.march`.
- **`Logger.format_json` writes valid JSON for every string.** It escaped only `\\`, `"`,
  `\n`, `\r` and `\t`, so any other control byte (a BEL in a message, say) went out raw. It
  now escapes them the way `Json.to_string` does (`\b`, `\f`, `\u00XX`).

- **`~H` forms with `conn` in scope lost their CSRF token, and could crash when the page was freed.** The token the desugar injects after a mutating `<form>` tag (`CSRF.tag_string(conn)`, a String) was typed by its span, which holds the whole template's type, `IOList`. Since the whole-template render, the String was linked into the page as an IOList node (rendering as nothing) and released with `__drop$IOList` (a segfault in forgepm's admin pages). Injected fragments are now typed `String`. Island SSR fragments go through the same path. Test: `test/native/h_sigil_csrf_fragment.march`.

- **A busy server's timer heap no longer grows with every timed wait that ends early.** The
  scheduler's timer heap has no cancellation: a timed park that is woken before its deadline
  leaves its entry behind until the deadline passes. Since HTTP handlers became green threads,
  every request's timed waits (a pool checkout, a socket read) left one, so the heap held about
  request rate x timeout entries. On macOS a 13k req/s database route grew the heap to 524,288
  entries (24 MB) in 20 s, RSS climbed with it, and every timer push and pop paid O(log n) for the
  dead entries under one global lock. When the heap fills, it now drops the entries whose proc
  has since parked again, woken or died (the same test the timer service applies when it pops
  one), and grows only if that frees less than a quarter of it; it also shrinks once mostly
  empty. The same route now holds RSS flat at about 14 MB. `send_after` entries are untouched.

- **`Random.int` no longer returns the same value for every call within a second.** It seeded
  from the Unix time in whole seconds; it now seeds from the seconds and the nanosecond part of
  the clock, avalanche-mixed so adjacent readings give unrelated values. Calls get different
  seeds once the clock has ticked between them (about a microsecond natively and in the
  interpreter, a millisecond on the JS backend), so calls in a tight native loop can still
  repeat; thread an Rng through `Random.range` for sequences. It still needs only `IO.Clock`.

- **The event-loop HTTP server no longer drops responses for a pipelining client that reads
  slowly.** When a pipelined batch filled the connection's iovec array (about 28 small
  responses), the server flushed it with a single `writev` and ignored the result; if the
  client's receive window was full, that `writev` failed with `EAGAIN` and those responses were
  lost, after their handlers had run. The batch now stops before running a request whose
  response might not fit, and leaves that request and the ones after it in the read buffer, so
  they are served once the pending write drains. Regression test: phase C1 of the native HTTP
  e2e test, which pipelines 6000 requests at a client with a 4 KB receive buffer.

- **The event-loop HTTP server gives a connection's memory back once it is idle or closed.**
  Each connection cost about 44 KB resident, and none of it came back after the connection
  closed: on macOS, 2,000 connect-then-close connections left RSS at 94 MB (from 5 MB), and a
  `wrk -c2000` run left it at 75 MB. Three things held it. `conn_state_t` carried its 8 KB
  deferred-write iovec array and 16 KB scratch snapshot inline, and the allocation `memset`
  wrote every page of them; they are now one block allocated on a connection's first deferred
  write. The 64 KB read buffer stayed with the connection for its whole life and across
  free-list reuse; it now starts at 16 KB and is freed whenever its bytes have all been served,
  so an idle keep-alive connection holds no read buffer and malloc hands the same few hot ones
  from connection to connection. And the per-thread free list kept every closed connection; it
  now keeps at most 16. The same 2,000 connections now leave RSS at 4 MB, and so does
  `wrk -c2000`. Pipelined plaintext CPU per request is unchanged within noise.

- **The event-loop HTTP server no longer hangs a connection whose pipelined requests fill a
  read.** The read path returns as soon as one complete request is buffered, without reading
  the socket dry. When that read had filled the buffer, the remaining bytes stayed in the
  socket, and since the loop is edge-triggered no new event announced them: the connection
  hung until the client gave up. 20,000 pipelined GETs sent at once got about 3,640 answers.
  Such a read now marks the connection, and the loop re-arms its read once the buffered
  requests are served.

- **A program built with AddressSanitizer on Linux no longer dies at its first socket wait.**
  The fdwait poller thread added for prompt socket wakes was started from the waiting green
  thread's stack. Under ASan, `pthread_create` runs with every signal blocked, so when glibc
  touched a green-stack page that had not been grown yet, the stack-growth fault could not be
  delivered and the kernel killed the process: exit 139, no report. It showed up as nodes
  segfaulting in the two-node sanitize gate, and `test_scheduler_fdwait` failed every time under
  `-fsanitize=address`. The poller is now started from the scheduler's own stack, like the
  resolver thread, before the waiter takes the fdwait lock.
- **`__try_call`, `__try_call_val`, `try_finally` and the REPL guard are safe on several threads at
  once.** They shared the test harness's process-global `jmp_buf` and message buffer, saving and
  restoring them around the call, so two threads inside a catcher at the same time overwrote
  each other's: a panic, or just Darwin's `setjmp` (which reloads its return address from the
  buffer), jumped onto the other thread's stack and crashed the process. Depot's
  `Pool.with_conn` runs every query under `__try_call_val`, so any server handling database
  requests on more than one thread could crash. Each catcher now pushes a frame of its own onto
  a per-green-thread chain (per OS thread off the scheduler), and `march_panic` unwinds to the
  innermost one. Messages, the `panic: ` / `todo: ` prefix, nesting, and what is reported to
  crash observers are unchanged.

- **A socket read no longer waits up to a millisecond for data that is already there.** A green
  thread waiting on a socket (`Socket.recv_exact`, `Socket.recv`, writes that fill the send
  buffer, TLS, HTTP client reads) always parked first and was woken only when the scheduler's
  preempt daemon next drained the poller, once per 1 ms quantum. A depot query receives six
  messages with two reads each, so a loopback query took ~12 ms instead of ~0.2 ms.
  `march_sched_wait_fd` now returns at once when the fd is already ready, and a poller thread
  wakes a parked waiter as soon as its fd fires: a depot point query on loopback went from
  12.4 ms to 0.17 ms.

- **Hot deploys of functions with names longer than 255 characters.** The reload server read a
  name into a 256-byte buffer, so a deploy naming a longer one (generated names in large
  programs run to 500 characters) failed with a misleading `ERR bad_cas_hash` or
  `ERR bad_format`, and a reply line too long for its buffer lost its newline and merged with
  the next. Names up to 4095 characters now work through every activation verb, a batch,
  restart replay, `VERSIONS`, `VERSIONS_DETAIL` and `ABI_QUERY`; a longer one is refused with
  `ERR name_too_long`. `WHICH` and `SOURCE` on the observe socket take names up to 2047.

- **A closure handed to `__try_call_val` (or `__try_call`) releases what it captured.** The
  thunk's environment was treated as not owning its captures, although each one had been given a
  reference when the closure was built, so every captured value leaked one reference per call.
  depot's `Pool.with_conn` wraps its callback this way (`__try_call_val(fn _ -> callback(conn))`)
  and leaked the callback closure on every pooled query, plus a reference to the connection.
  A caught panic also frees the thunk's environment, including when the thunk does more work
  after the call that panicked.

- **An oversized HTTP request now gets a 413 in every mode.** The event-loop server closed
  the connection without a response, and the thread-pool server sent none over TLS. The
  event loop also no longer keeps a read buffer grown for a large upload once the request
  is served.

- **The scheduler's pid table no longer grows with every proc ever spawned.** It was one array
  indexed by pid; pids are never reused, so it doubled with the highest pid and kept every
  superseded copy, about 16 bytes per spawn for the life of the process. A server that spawns a
  task per request (each checkout from depot's `Pool` runs one) grew without bound. The table is
  now a directory of 512-pid chunks, and a chunk is freed once its procs are gone, so it tracks the
  procs alive. Walks over it (idle detection, hot-reload stops) now skip empty ranges.
- **`run_until_idle()` waits for a proc a timer is waking.** Between a timer firing and the wake
  it delivers, the parked proc looked idle with no timer pending, so `run_until_idle()` could
  return before, for instance, a supervisor's delayed restart had run (about 1 run in 100 under
  load, after a kill).
- **An HTTP server no longer holds a scheduler thread for its whole life.** The thread-pool
  server's accept loop sat in `select()` on the main green thread, and the event-loop server
  waited for its threads with `pthread_join` there. Either way one scheduler thread was gone for
  good. The runtime starts one scheduler per CPU, so on a one-CPU machine none was left, and
  anything a handler started on the scheduler (`Task.async`, `actor_call`, a depot `Pool`
  checkout) waited for ever: every database request in forgepm hung on a 1-vCPU host. The accept
  loop now runs on its own OS thread, and both servers wait through the new
  `march_sched_join_threads`, which joins on a helper thread while the green thread parks.
  New one-scheduler cases in the pooled-actor HTTP tests (`MARCH_NUM_SCHEDULERS=1`, both servers).

- **An expired `Vault` entry is freed, not just hidden.** It used to stay in the table, value and
  all, until the same key was written or dropped. A read only skipped it, because it holds the
  shard's read lock, and nothing swept. A cache keyed by request path kept every entry it ever
  stored. Now each write sweeps its own shard of the table, at most once a second, and a read
  that finds its key expired unlinks it. Either way the stdlib's reap releases the value with its
  typed drop. `Vault.incr` now reaps too, and the module doc no longer claims that expired entries
  are "evicted on access". A table that is never written again keeps its expired entries until it
  is closed.
- **Compiled HTTP servers free the procs their handlers spawn again.** `HttpServer.listen`
  holds a scheduler thread until shutdown (the accept loop, or the event loop's `pthread_join`).
  That thread kept its last quiescent-state announcement for ever, which pinned the reclaim epoch:
  no proc that exited afterwards was freed, about 550 bytes per task a handler spawned. Every
  checkout from depot's `Pool` runs one, so the pool leaked on every request. The thread now
  leaves QSBR mode for the blocking stretch (`march_reclaim_block_begin`/`_end`). The pooled-actor
  HTTP test now checks that the dead procs are freed.
- **`File.write` and `File.append` now return `Err` when the write fails.** They buffered through
  stdio and checked only how many bytes were buffered, ignoring the result of the final flush, so
  a write the kernel refused (a full disk, an I/O error, a file-size limit) came back `Ok` with the
  data lost. Every step is now checked, in compiled code and in the interpreter, and the failure
  is an `IoError` carrying the path and the OS reason. The payload also goes to the kernel in a
  single write, so lines appended by concurrent writers no longer interleave.
- **TCP client sockets no longer stall ~40 ms per request on Linux.** `Socket.connect` /
  `Socket.connect_timeout` (and so `Tls.connect` and every HTTP client) left Nagle on. A client that
  writes a request as several small writes and then waits for the reply, as depot does for every
  Postgres query (Parse/Bind/Describe/Execute/Sync), had every write after the first held until the
  peer's delayed ACK, ~40 ms on Linux: forgepm paid 42 ms per query. Client sockets now set
  `TCP_NODELAY` after connecting, as accepted HTTP server sockets already did, in both the compiled
  runtime and the interpreter. macOS loopback never showed it. Regression test:
  `test/native/tcp_client_nodelay.march` (825 ms for 20 round trips on Linux before, a few ms after).
- **`forge fix` no longer writes a capture set that rejects every caller of a callback with three
  or more arguments.** For `f : A -> Int -> Int -> B` the `capture_into_pure` fix wrote
  `f : A -> (Int -> Int -> B needs ()) needs c`, which then failed each call site with
  `capture_exceeds_param`. It now writes `f : A -> Int -> Int -> B needs c`.
- **Refinement checking no longer stalls on a record or tuple with a `Float` field.** z3 4.16.0
  can loop forever building the counterexample for such a query; each one cost a 60-second wait,
  ended in a `solver_unavailable` warning, and was paid again by every file that loaded the
  library (`forge fix` on one project took 14 minutes). The verdict is now taken without the
  model, and the model is given one second. `march --check` on that project's first file went
  from 184 s to 13 s cold.
- **`forge test` no longer asks a test module to declare capabilities its tests never use.** In a
  test build, every capability used anywhere in the program was charged to the test module
  (`cap_ceiling`: a Markdown test was asked for `needs IO.NetListen` because the library also has
  a dev server). The module that makes the call is charged, as in a release build. A test that
  really performs IO still needs the line: a test file runs under its module's `needs`.
- **A top-level function of yours named like a Prelude function (`map`) no longer breaks
  the Prelude or its capability checks.** Compiled, `println` of a list called your `map`
  from inside the Prelude's `impl Show(List)` and crashed with SIGSEGV. The capability
  checks also merged the two functions, so a file-reading `map` made
  `restrict IO.Console do println("x") end` fail with "`println` needs `IO.FileRead`", and
  `main`'s grant reported a false chain through `show`. The Prelude no longer calls a name
  you may shadow, the check that rejects a shadowed name the Prelude does call now also
  looks inside its `impl` blocks, and your function keeps its own capability row.
- **The compiled capability ceiling charges a function passed as a value.** A nested module
  that handed a capability-bearing stdlib function out as a value (`apply1(File.read, p)`)
  built under the ceiling, although the same call wrapped in a lambda was refused, and
  `--check` refused it too. The module passing the function now answers for its authority.
- **User code can no longer open the standard library's own Vault tables by name.** Code
  holding `IO.Mut` could `Vault.open("node_queue_sinks")` (or any `net_kernel_*`,
  `session_node_*`, `cluster_node_*` table) and read or replace a cluster node's internal
  state. Those tables now live under the reserved prefix `__march.`; opening a `__march.`
  name from user code returns `Err(CapError("IO.Mut", name, ByVaultType, "the name is
  reserved for the standard library"))`, through `Vault.open`, `new`, `whereis`, the `ns_*`
  helpers and `Config.new_store`, and a literal one is the compile-time error
  `cap_reserved_name`. New: `NodeQueue.local_sinks()` counts this process's live local
  (loopback) queues, and `SessionNode.offer_keys()` the entries its session offers hold.
- **`@[deprecated("...")]` on an `actor` is now a parse error.** It was accepted and
  dropped, so no use of the actor ever warned. The attribute marks functions only (as the
  errors for a `type` and a `mod` already said); the hint says what to do instead.
- **A literal URL outside a scoped dependency grant is reported at compile time through every
  `@[net_dest]` entry point.** The check knew its entry points from a hand-kept list that
  missed `HttpTransport.simple_get_scoped`, so such a call was refused only at run time. The
  list is now read from the `@[net_dest(url)]` attribute (`dep_grant_scope`).
- **`cap_restrict` errors point at the reference that is the problem.** When a `restrict`
  block called a local `fn go` and later the top-level `go`, the caret was on the local call; a
  function used as a value was reported at the `restrict` keyword. Both now point at the
  reference itself. The `let?` hint for a computed scope prints a non-ASCII string as written,
  not as byte escapes.
- **The interpreter's memo of `restrict` layers is bounded**, so a long REPL session that keeps
  defining functions with `restrict` blocks no longer grows it for the life of the process.
- **The in-browser March launches with an authority.** The "Try it" REPL never set a launch
  authority, so a `main` with a scoped request (`needs IO.Mut("allowed")`) was not held to it.
  The session now launches as the terminal REPL does, and a `main` that declares `needs` runs
  under its own request.
- **A host-scoped module may use a socket it was handed.** `Socket.write(s, ...)` and
  `Tls.connect(s, ...)` in a module with `needs IO.NetConnect("host")` were refused with
  `cap_host_unproven`, though a `Socket` can only come from a checked open. Opening a
  connection is judged as before.
- **Interpreted and compiled runs agree on the frame of a function named `main`.** The
  interpreter ignored the `needs` clause of every `main`; only the entry `main`'s clause is the
  launch request. A scoped clause on another module's `main` is now enforced in both.
- **Interpreter-mode `forge test` no longer runs the stdlib's doctests in every test file.**
  `march test` (and `MARCH_TEST_INTERPRETER=1 forge test`, `forge test --coverage`) ran the
  stdlib's roughly 2,400 doctests once per project test file, in that file's scope, so a test
  file that declared its own `identity` or `filter` failed doctests it did not write. A project's
  test file now runs its own tests and the doctests of the project's code. The stdlib's doctests
  still run from the stdlib's own test files.
- **`forge audit` compares dependency grants as scopes, not as text.** Replacing a grant entry
  with a narrower one (`IO.Network` with `IO.NetConnect("a.test")`, a directory with one inside
  it) was reported as "its grant now ALSO allows" and failed the audit, as did reordered scope
  options or a path written with a trailing `/`. An entry is now new only when no recorded
  entry contains it.
- **`march dap` reads `MARCH_LIB_PATH` and `MARCH_DEP_GRANTS` from the launch configuration's
  `env`.** The debug adapter took the dependency grants only from the server's own environment
  and loaded no library-path modules, so a program that calls a dependency could not be
  debugged. Each launch now loads the modules on the library path and installs that launch's
  grants.
- **REPL: `:load FILE` runs the dependency-grant checks.** `march repl FILE` checked its entry
  against the dependency grants before loading it, but a file loaded later with `:load` or
  `:reload` skipped the check (a violation was still refused at run time). Under grants, `:load`
  now refuses a file with a `[dep_grant_…]` or `[dep_module_conflict]` diagnostic, in the JIT and
  the interpreter REPL, and the session continues.
- **Editor: capability errors on `main`'s grant and on a function's `needs` bound now show while
  you type.** The language server's edit-time check skipped the checks `march --check` runs at
  the end of a module, so `cap_grant`, `cap_grant_exceeded` and `cap_bound` appeared only on the
  command line.

- **Control-plane `STATUS` no longer shows a failure a node has recovered from.** The
  leader kept a node's failed step from an earlier, halted release even after a later
  release succeeded on that node. It now drops it once the node reports no failure while
  holding a newer release.

- **`forge notebook FILE` renders a notebook again.** The command read the file name as an
  unknown subcommand, the renderer no longer typechecked, and a cell that printed was a
  capability error. All fixed; `examples/intro_notebook.mnb` renders with every cell
  evaluated, and a test runs it.

- **A nested supervisor starts its children under the interpreter.** With `Top` supervising
  `Mid` supervising `Leaf`, `march run` and `march test` created `Mid` without its `Leaf`
  (the child field kept its `init` value), on the first spawn and on every restart of `Mid`.
  Compiled programs were not affected.

- **Browser (wasm32) programs can split, trim and parse strings.** The wasm32 runtime's
  `String.split`, `split_first`, `replace`, `replace_all`, `trim`, case conversion,
  `repeat`, `reverse`, padding, `last_index_of` and `to_float` were stubs that returned an
  empty list, the input or `None`, so a program that parsed text computed wrong results
  without an error. They now match the native runtime. `String.index_of` and `to_int`
  were wrong there too (a miss came back as `Some`, `"12abc"` parsed as 12) and are
  fixed. One limit remains on wasm32: an `Int` inside `Some` keeps 31 bits, so
  `String.to_int` fails for a value outside `[-2^30, 2^30)`.

## [0.9.0] - 2026-12-06

### Added

- **`forge login` and `forge logout`.** `forge login` logs you in through the browser, like
  `gh auth login`: it shows a one-time code, opens the registry's `/device` page, and once you sign
  in there as usual (password and 2FA on the website, never in the CLI) and approve, it stores a
  short-lived publish key (30 days by default, `--ttl-days` up to 90) in the macOS Keychain, or
  libsecret via `secret-tool` on Linux. On macOS the Keychain item trusts only the `forge` binary,
  so any other program that asks for it, including `security find-generic-password`, gets an
  allow/deny prompt. The key is never printed or written to a file. Login needs an interactive
  terminal (one "press Enter" prompt), so it refuses to run from a script, pipe, CI job or coding
  agent. Logging in again revokes the key it replaces. `forge logout` revokes the key on the
  registry and removes it from the store. (forgepm `specs/2026-12-04-forge-login-key-expiry.md`
  phase C; server side ForgePM/forgepm#55.)

- **A library's public function with a bare callback parameter is now a warning,
  `capture_bare_callback`.** Since this release a bare function type in a public signature
  captures nothing, so `fn register(name : String, performer : String -> Result((), String))`
  rejects every performer that does IO. The library's own build stayed clean, because nothing in
  the library passes one; its callers found out when their call failed with
  `capture_into_pure`, which they cannot fix in the library. `forge build`, `forge check` and
  `forge fix` now check a `type = "lib"` package with `--library`, which reports each such
  function where it is defined. The warning's fix, which `forge fix` applies, writes a capture
  variable on the parameter and in the clause (`performer : ... needs c) : String needs c`); when
  the function also returns what the callback carries, the fix is offered but not applied, since
  the result needs the variable too. Write `needs ()` on a callback that is pure on purpose.
  Off for apps and for a dependency's code.

- **A discarded capability refusal is now a warning, `cap_result_discarded`.** A capability
  operation's `Result(_, CapError)` written as a statement (any line of a block but its last),
  or returned from `main`, used to be dropped without a word, so a refusal was silent:
  `server |> HttpServer.listen()`, `HttpServer.bind_host(...)`, `File.write(...)`, and the
  registry calls `Actor.register` / `unregister` / `whereis` / `registered` that return a
  `Result` since this release. The warning's fix, which `forge fix` applies, wraps the call in
  `Authority.must(...)` (it panics with the refusal's description); `let _ = ...` discards the
  result on purpose and stays silent. Console output is exempt: a `println` on its own line, a
  helper whose result is a `println`'s, and a `main` ending in one need nothing. It is a
  warning, so every program that compiled before still compiles.

### Removed

- **Breaking: `fn main(c : Cap(IO.X))` is an error.** The `Cap`-parameter form of `main`,
  deprecated in 0.8 (`deprecated_main_cap`), is now `main_signature`, with the same fix:
  `forge fix` rewrites it to `fn main() needs IO.X`. The `cap_narrow` and `root_cap`
  builtins are gone with it (a reference is still reported as `cap_narrow_retired` /
  `root_cap_reference`), as are the diagnostics only that form could reach
  (`deprecated_main_cap`, `cap_mismatch`, `cap_narrow_invalid`, `cap_widen`,
  `cap_root_broad`). Proof capabilities, `mint_cap()` and `cap_impl` are unchanged.

### Changed

- **A log line with no appender registered is one write, not about eight.** The stderr fallback
  (`[LEVEL] msg {k=v, ...}`) used to reach unbuffered stderr one piece at a time — every `fputc`,
  `fwrite` and `fputs` its own `write(2)` — while holding the logger mutex. The line is now built in a
  buffer outside the mutex and written in one `fwrite`, so concurrent lines can no longer interleave
  mid-line either. Output is byte-for-byte unchanged. In a Bastion app, whose default pipeline logs
  every request, this cut CPU per plaintext request from about 58 µs to 14 µs (19.5k → 78k requests/s
  on one core, macOS arm64).

- **`forge publish` and `forge retire` read the key that `forge login` stored, and honour
  `FORGE_TOKEN` only in CI** (`CI` or `GITHUB_ACTIONS` set to `true`/`1`). Outside CI an exported
  `FORGE_TOKEN` is ignored with a warning to remove it, because every program you run, coding
  agents included, can read your environment. Run `forge login` once instead. The key now reaches
  the registry client on its stdin rather than in its environment, and is stripped from the
  environment of every registry subprocess, `forge deps` included.

- **Compiling or checking a program without refinements is faster.** When a program has no
  refinement, proof, assertion or `cap` declaration of its own and calls no standard-library
  function with a precondition, the refinement checker now skips its standard-library work. That
  is about 0.6 s of every such compile or check (about 1.5 s on a cold verification cache). The
  diagnostics are unchanged. `MARCH_REFINE_SKIP=0` turns it off.

- **`march --check` is faster.** A check no longer lowers the whole standard library to run the
  capability ceiling; it lowers only what the program reaches, as `--compile` already did. That
  is about 0.2 s of a 1.5 to 2 s check of a small program. The diagnostics are unchanged.
  `--timings` now also shows the check's lowering (`check-lower`, `check-pre-opt`).

- **A `let` bound to a call no longer gets a polymorphic type (may break code).** When a
  block `let` binds a non-function value computed by a call, such as `let xs = mk()` or
  `let es = record_entries(r)`, it now has one type, taken from its uses. Before, each use
  could pick a different type. Using it at two types is now a `type_mismatch`: for example,
  `Cons(1, xs)` and `Cons("a", xs)` with the same `xs`. One case passes the checker and
  goes wrong at run time. `record_entries` returns a single list, so all its values share
  one type. Reading a `Bool` field and a `String` field from the same list now gives both
  the same type. If the values only reach `to_string` or `==`, nothing reports an error and
  the program misreads them. (depot's `create_index` read `unique` and `name` this way; fixed
  in depot 0.4.1.) To fix: read each field with `record_get(r, "field")`, or call the producer
  once for each type. Functions, literals, variables, lambdas and constructors are still
  generalized.

- **The compiler's major GC runs less often.** It starts with `space_overhead` 200 instead of
  OCaml's 120: 3-4% faster compiles and checks, for 4-26% more peak memory.
  `OCAMLRUNPARAM=o=120` restores the old pacing.

- **Native Linux builds link with lld when `ld.lld` is on `PATH`.** About 0.17 s off a
  build of a large program (0.27 s -> 0.10 s for forgepm's link). Not for cross,
  `--static`, sanitizer or hot-reload builds; `MARCH_NO_LLD=1` turns it off.
- **`--timings` splits the refinement stage.** It now prints `infer`, `refine`, `div-overflow`
  and `panic-surface` stamps, so the refinement checker's share of a compile is visible without a
  patched compiler.
- **The stdlib typecheck cache no longer hashes the whole stdlib AST.** Its key is now
  the stdlib files' digest (already read to load them), the target and which modules a
  project shadows, instead of a Marshal of every stdlib declaration on every compile
  (0.07-0.1 s).
- **Code generation no longer rescans the emitted module for atom calls.** Whether to
  emit the atom name table was decided by copying and searching the whole module text up
  to four times (0.2 s on a 21 MB module); the emitter now records it as it writes the
  calls. The emitted code is unchanged.
- **Compiles skip the allocation analysis when nothing reads it.** The transitive
  allocating/retaining sets behind `@[no_alloc]` were computed on every compile; they
  are now computed only for a program with an allocation contract or a `NoAlloc`
  policy, or for `--report-contracts` and the editor. 0.2-0.9 s off a compile.
- **`march check` lowers the program once.** When both the allocation-contract pass and
  the capability pass ran, each lowered the whole program and ran the TIR pipeline on it.
  They now share one lowering and one run (native targets, outside `--test`, no
  allocation obligation), saving ~1.8 s of a ~9 s check of depot's `lib/`.
- **`march check` no longer lowers every program that uses depot.** The check's
  allocation-contract pass ran a full extra lowering whenever any module in the
  program (dependencies included) declared a `resource`, as depot does. It now runs
  without an obligation only when the checked code can reach a parallel combinator
  (`List.pmap`, `Parallel.*`, `Task.async_stream`) or declares a `NoAlloc` policy
  type, the only cases it can report on. `march check` of depot's own `lib/` drops
  from ~9 s to ~3 s.

- **Breaking: a bare function type in a public signature captures nothing.** In a public
  `fn`'s written parameter and result types, an arrow (or a type that holds function values)
  written without `needs` now means the set `()`. Passing a function that captures something
  to such a parameter is `capture_into_pure`; returning one through such a result is
  `capture_exceeds_signature`. Write a capture variable to accept one
  (`f : a -> b needs c`), and list it in the clause when the function calls it
  (`... : List(b) needs c do`): a public function that runs a parameter's variable without
  listing it is the new `capture_unlisted_call`. Each finding carries a fix that `forge fix`
  applies. Unannotated parameters stay inferred and private functions are unaffected. The
  rules are errors in every package, dependencies included, and at a call held to a
  dependency's signature: a dependency that has not migrated stops compiling until its author
  runs `forge fix`. The standard library's public signatures are migrated
  (`scripts/capture-migrate.py` does the same for a project). See "Writing capture sets in a
  public signature" in the capabilities reference.
- **`forge build` checks an app's other `lib/` files while it compiles the entry**, instead of
  before. The output and exit status are what they were: the check's diagnostics, then the
  compile's, and a broken orphan module still fails the build with "typecheck failed". A build
  after an edit takes about as long as the longer of the two steps: forgepm's drops from ~27 s to
  ~17 s. The compile writes into a staging directory, so a failed check or compile no longer
  touches the previous build's binary.
- **Callers of a public function see its written capture sets.** A call now takes each
  position the signature writes as written, not as the body happens to use it: a result
  `(Int -> Int needs c)` captures what the argument for `c` captures, a result written with
  scopes captures them, and a clause `needs c` runs what the argument for `c` carries. A body
  edit that stays inside its signature no longer changes any caller's verdict. A caller can
  now be rejected where it was accepted before, when the callee's body did less than its
  signature says. Unannotated parameters and results and type variables are unchanged.
- **`forge fix` checks a project in one compiler run.** It used to run
  `march --check-json` once per file, and each run typechecked the whole dependency graph again
  (about 10 minutes on a 76-file project, 4 on conduit). `march --check-json` now accepts
  several files: the first is the entry, and one run reports every file's diagnostics with
  their fixes, each fix still verified against its own file. On conduit (45 files) a pass
  drops from about 9 minutes to 16 s, with the same edits. `forge fix PATH...` and
  `forge fix --contracts` still check one file at a time.

### Fixed

- **A hot patch to a function with many callers no longer fails as `ERR bad_signature`.** The
  reload server sorted an `ACTIVATE` line's `callers:` list into a 1 KiB buffer and silently
  dropped the rest, then checked the signature against the shortened list. A page layout that 11
  pages call (a 1,899-byte list) could never be hot-deployed. The list now gets the full line
  length, and one with more names than the server holds is refused as
  `ERR bad_format callers_too_long`. `ACTIVATE2` also no longer reads past its signed-message
  buffer when the message is long.
- **`forge deploy hot --target` and `--module-prefix` take effect.** Both flags were parsed and
  then ignored, so `--target linux/amd64` built a native patch that the Linux server refused as
  built for another target. They now override `forge.toml`'s `[hot-reload]` `target` and
  `module_prefix` for that deploy.
- **A hot deploy now reaches a running HTTP server's requests.** `HttpServer` calls one pipeline
  closure, built at boot, for every request, and a closure runs the code of the epoch that created
  it. So `forge deploy hot` activated cleanly but the server kept answering with boot code until
  the next restart. Each request now runs as fresh work: a call into hot-reloadable code goes to
  the newest deployed version when its signature matches the one the calling code was built
  against, and stays on the old version when the signature changed. Closures stored and called
  outside a request still run the code that created them.
- **The editor shows `capture_bare_callback` in a library package.** The language server did not
  turn the warning on, so a bare callback parameter in a `type = "lib"` package went unreported
  until `forge build`.
- **A local helper no longer makes its function "run" a parameter it only wraps.** A function
  whose local helper put a parameter's function inside a new closure got `capture_unlisted_call`
  ("`map` runs `cmd`") though nothing called it. A helper that does call it is still reported.
- **A type no longer counts as holding functions because another module's type of the same name
  does.** The capture pass merged declared types by bare name, so bastion's
  `IslandSocket.SocketConfig` (two strings) was treated like the stdlib's
  `ChannelSocket.SocketConfig`, which holds functions. With two such types the pass now looks the
  type up by its qualified name; the new `capture_bare_callback` warning had flagged parameters
  of the plain one.
- **`forge format` no longer destroys files.** It ran whatever `march` came first on PATH,
  which could be an old release without the formatter's safety check: on a real project that
  wrote a file that no longer parsed and dropped comments across the codebase. It now formats
  in-process with the formatter it was built with, and leaves any file it cannot format
  unchanged.
- **`march fmt` / `forge format` keep every comment.** A comment inside a function body was
  moved out of the function, and one after the last declaration or after the module was
  deleted. A declaration with a comment inside it is now kept as written (re-indented), file
  headers and trailing comments stay where they were, and the formatter refuses to write any
  output that loses a comment. Blank lines between statements are kept.
- **`march fmt` no longer breaks `~H"""${a}${b}"""`.** Two interpolations with nothing between
  them made the formatter print a sigil that did not parse.
- **`march fmt` wraps long calls and `++` chains** one argument or operand per line instead of
  joining a hand-wrapped expression into one very long line.

- **`capture_into_pure` now fixes a callee in another file of your project.** Passing a
  capturing closure to a bare callback parameter of a function in another module
  (`Repo.transaction(f : DbConn -> Result(a, String))` called from a controller) used to
  show the `needs c` header only as a note, and `forge fix` reported "no auto-fixable
  diagnostics found". The fix now edits the callee's header, shown under that file's name,
  and `forge fix` applies it. It never edits a dependency's signature: a library callback
  still has to be given `needs c` by the library. In `--check-json` such an edit carries a
  `"file"` field.

- **`forge fix` migrates a function type inside a type argument.** A parameter such as
  `fs : List(Int -> Int)` given a capturing closure (`capture_into_pure`) now carries a fix
  that `forge fix` applies, `fs : List(Int -> Int) needs c` plus `needs c` on the function
  when its body calls one, instead of help text alone. A capture set written inside a type
  argument, `List(Int -> Int needs c)`, now parses; it used to be reported as the enclosing
  `mod` having no matching `end`.
- **Regex: `\n`, `\r` and `\t` outside a character class match a newline, carriage return
  and tab.** They matched the letters `n`, `r` and `t`, while `[\n]` already matched a newline.
- **A bad `--grant` names `--grant`.** `march --grant BAD file.march`, `march repl --grant BAD`
  and `march test --grant BAD` reported `march: MARCH_GRANT is not a scope list` (or
  `MARCH_GRANT grants ...`), naming a variable the user never set; they now say `--grant`. A
  trailing `march repl --grant` with no value now reports the missing value instead of trying to
  open a preload file named `--grant`.
- **Security: `Tls.set_groups` with only post-quantum groups now requires post-quantum key
  exchange ([#1400](https://github.com/march-language/march/issues/1400)).** The documented
  way to require it, `Tls.set_groups(ctx, ["X25519MLKEM768"])`, only set the offered group
  list, so a peer limited to TLS 1.2 could still complete a classical RSA key exchange, which
  ignores that list. A list of ML-KEM groups only now raises the context's minimum version to
  TLS 1.3, and `Tls.connect` / `Tls.accept` refuse a handshake that did not agree on an ML-KEM
  group. A list that includes a classical group is unchanged: preference only.

- **A dependency's capture errors no longer depend on how it is called.** What a caller passed
  to a parameter a public signature writes, or to a parameter of a function value returned
  through a written result type (`: ((Conn needs ()) -> Conn)`), flowed on into the callee's
  body, so a dependency whose own check was clean could fail inside its own files in one app
  and not another. The body is now checked once, against its signature (a written input is
  what the signature lets in), and a caller that passes more is told at its own call:
  `capture_into_pure` / `capture_exceeds_param`, including the new "`Dep.plug` returns a
  function that takes a `Conn` that captures nothing, but it is given one that captures `IO`".
  A caller can be rejected where it was accepted before when it passes a returned function
  more than its written parameter allows.
- **`forge fix` writes a capture set on an arrow without widening the values inside it.** For a
  public function returning a closure over a type that holds functions (a plug,
  `fn serve(cfg) : Conn -> Conn`), the `capture_exceeds_signature` fix wrote
  `(Conn -> Conn needs IO.FileRead)`, which also made both `Conn`s capture `IO.FileRead`, so
  every function taking a bare `Conn` refused the plug's result and the fix was only offered as
  a guess. It now writes `((Conn needs ()) -> (Conn needs ()) needs IO.FileRead)`, leaving a
  position bare only where the body's value there does reach the set
  (`((Conn needs ()) -> Conn needs IO)`). The `capture_into_pure` fix on a callback parameter
  does the same (`p : (Conn needs ()) -> (Conn needs ()) needs c`).
- **`forge fix` fixes a plug together with the public wrappers that return it.** When
  `fn serve_with_config(cfg) : Conn -> Conn` got its `capture_exceeds_signature` fix, the
  functions returning its result through their own bare `Conn -> Conn` (`fn serve()`,
  `fn serve_with_prefix(p)`) then reported the same error, so the fix was only offered as a
  guess and `forge fix` skipped all three. The fix now writes the same set on each such wrapper
  in the file (and on their wrappers), and is applied when the whole edit checks clean.

- **`march`, `forge` and the language server no longer hang or crash on a symbolic-link
  cycle.** A source directory holding a link back to itself (`sub -> .`) made every recursive
  directory walk descend through it again and again. With two such links `march --check` never
  returned, `forge build`, `forge test`, `forge lint`, `forge format` and the other forge
  commands that scan a tree died with "Too many levels of symbolic links", and the language
  server listed each file thousands of times until its index cap cut it short. A link back to
  a directory on the current path is now not entered again. A link to any other directory is
  still followed.
- **Security: run-time path scopes follow symbolic links, and a module's own path scope is
  enforced.** A path target was matched against its scope lexically, so a symbolic link inside
  `IO.FileRead("/srv/")` that points at `/etc/passwd`, a dangling link (a write creates the file
  outside), or a `..` after a link was admitted. The target and each scope path are now
  compared as the paths the filesystem reaches, in every runtime, so those are refused and a
  scope written through a link (`/tmp` on macOS) admits what lies under its target (a link
  swapped between the check and the open is still not seen). A scoped `needs` on a nested or
  library module was not enforced at all for a computed path (`Lib.rd("/etc/" ++ "hosts")`
  read the file) and, for a literal path, a nested module was judged by its parent's line:
  a path the module's code computes is now checked against the module's own scope where it
  is used (`Err(CapError(..., ByModNeeds("Lib"), ...))`), and the literal check reads the
  module's own `needs` in every function, actor handler, impl method and test.
- **Doctests run under the authority their module declares.** `march test` (and `forge test`)
  ran every `march>` doctest with the full authority, so a doctest could read files, the
  environment or the network beyond what its library's `needs` line allows. Each documented
  function's doctests now run under its own module's `needs` line (a module without one
  requests nothing), narrowed by the function's own `needs` clause; a refusal names the
  module (`refused by module Lib's needs (...)`). `--grant` still narrows them. The stdlib's
  `Env`, `Task`, `Control`, `Cluster` and `Authority` modules gained the `needs` line their
  doctests use.
- **JS: `try_finally` over an async action keeps the authority right.** On `--target js`, a
  `try_finally` whose action awaits (it calls a `blocking` extern) handed back a pending
  promise. The caller went on at once, so the action's code after its `await` ran under
  whatever authority was in force then, wider than its scoped `needs` allowed, and a wider
  captured function value's authority stayed in force in the narrower frame that ran it.
  The call is now awaited and the authority is restored when the promise settles. The
  caller also gets the action's value instead of the promise.
- **An app's root module no longer reorders its other modules wrongly.** When a project has a
  root module named like its namespace (`mod App` in `lib/app.march`), a qualified call such as
  `App.Config.port()` also counted as a dependency on `App`. In a `forge test` build that false
  dependency could put a module's callers ahead of the module, so an unannotated polymorphic
  function got its type fixed by the first caller and later callers failed with `type_mismatch`;
  `forge build` of the same project was clean. A qualified name now depends only on the module
  that defines it.
- **Security: the actor name registry is checked at run time.** `Actor.register`,
  `Actor.unregister`, `Actor.whereis` and `Actor.registered` were judged against
  `IO.Registry` at compile time only, so a narrowed launch (`MARCH_GRANT` without
  `IO.Registry`), a `restrict` block, or a function's `needs IO.Registry("logger")` given a
  computed name did not stop them: a program could register, release or resolve any name.
  Each now calls `Authority.check("IO.Registry", name)` first (`Actor.registered`, which
  lists every name, checks the target `""`, which only an unscoped `IO.Registry` admits) and
  leaves the registry untouched when refused. **Breaking:** they return
  `Result(Bool, CapError)`, `Result(Option(Pid), CapError)` and
  `Result(List(String), CapError)`; write `Authority.must(...)` where a program held the
  authority already. The raw `actor_register` / `actor_unregister` builtins, which skipped
  the check, are now internal to the standard library like the other two. The check costs
  about 15 ns per operation when no scope is in force. The stdlib-only error for
  `task_spawn_link` no longer suggests `Task.async`, which links nothing: it says there is
  no replacement, since only the interpreter links a task to an actor.
- **`forge build` and `forge check` no longer re-run the check when nothing changed and it only
  had warnings.** forge cached a check only when it printed no errors and no warnings, so a
  project with one warning re-checked every file on every build. A passing check is now cached
  with its diagnostics, which a repeat build prints again with the same counts; a check with
  errors still runs every time. A no-change `forge build` of forgepm drops from 22-53 s to
  0.5-0.7 s. The cache key now also covers every source on the library path, so editing a
  `path = "..."` dependency in place re-checks (it used to be skipped). `forge new` adds
  `/.forge/check-cache/` to `.gitignore`; a project that commits that directory can delete it.
- `march check` and `forge build` on multi-file projects no longer re-parse every library file
  once per checked file. Checking forgepm's 77 files drops from 82 s to 9 s, with the same
  output. `MARCH_NO_RESOLVER_CACHE=1` turns the cache off.
- **A stopping HTTP server no longer waits on keep-alive connections.** On SIGTERM or SIGINT
  the thread-pool server stopped accepting and then joined its workers, and a worker serving a
  keep-alive connection sat in its idle wait: up to the 60 s idle timeout, and indefinitely
  for a client whose requests kept resetting it. A `systemctl restart` therefore stalled for
  the unit's whole stop timeout and ended in SIGKILL while the old process kept answering
  requests (a production server took 91 s). An idle connection now closes within about 250 ms
  of the signal, and once a stop is requested every response says `Connection: close`. A
  request that is already partly received still finishes under its normal deadlines. The
  event-loop server is unchanged (not measured).

- A compiled `from_json` (or `from_json_events`) on a type whose name another module also
  declares no longer fails with "ambiguous interface-method call to `JsonFrom$T.from_json`".
  An island with its own `type State` hit this, because the standard library declares `State`
  types too; the interpreter was unaffected.
- A compiled program no longer segfaults when a `let` bound to a call that builds `None`s
  (`let xs = List.map(r, fn _ -> None)`) is later used at `Option(Float)`. Such a `let`
  (a non-function value that is not a literal, variable, lambda or constructor) is no longer
  let-generalized, so its type comes from its uses.
- A destructured result tuple (`let (d2, v) = observe(d)`) is now released when the scope
  ends in a record literal with a literal field (`{ d: d2, n: v, minute: 0 }`). Before, every
  call leaked the tuple and what it held, which made a fold over a detector record peak at
  3.6 GB.

## [0.8.1] - 2026-12-01

### Added

- Capture sets can be written in a public function's signature and in a declared type's
  field: `f : a -> b needs c`, `: (Client needs IO.NetConnect("h"))`, `needs (c, IO.Console)`,
  and capture variables in a function's clause (`needs c`, which sets no run-time limit). A
  written set is checked: a result that reaches more than its written set is
  `capture_exceeds_signature`, a value passed to (or stored in) a position whose written scopes
  it exceeds is `capture_exceeds_param`, and a set written where nothing reads it is
  `capture_set_misplaced`. A public function that keeps a handle parameter it does not name in
  its result type gets the warning `capture_borrow_escape`. Nothing that compiled before is
  rejected. See "Writing capture sets in a public signature" in the capabilities reference.
- **Browser wasm32 builds run pure-March numeric code.** The freestanding
  runtime now supplies Float boxes, `NativeArray` float and int arrays,
  user `panic`, and the 128-bit multiply that checked `Int` multiplication
  needs, so a library such as an anomaly detector builds for the browser
  without the embedder writing runtime C. With `-DMARCH_WASM_HOST_MATH`
  every `Math` function without a Wasm instruction (`log`, `exp`, `pow`,
  `tan`, …) is a `math.<name>` host import, not only `sin` and `cos`.
  A native-array setter updates a sole owner in place and copies a shared
  array.

### Changed

- **`Json.parse` and `JsonStream` reject a raw control character inside a string.** They
  accepted a literal newline, tab or other byte below `0x20`, which RFC 8259 forbids and
  browsers refuse, so broken output round-tripped through March unnoticed. Input that
  relied on this now returns an error; write the character as an escape (`\n`, `\t`,
  `\u0001`). `Json.to_string` already escapes them.
- **The standard library's refinement verdicts are cached machine-wide.** A new project (or a
  fresh CI checkout) used to ask z3 the same few hundred standard-library proof queries on its
  first compile; their answers now also live in `~/.march/cas/vc` and are reused by every
  project, so only your own code's queries reach z3 (your verdicts stay in the project's own
  cache). Diagnostics and emitted code are unchanged. Clear it with `rm -rf ~/.march/cas/vc`;
  `MARCH_VC_GLOBAL=0` turns it off.
- **Refinement counterexamples list their bindings in a fixed order** (by name). The order used
  to follow the solver's earlier queries, so the same error could print `n(in) = 6` before or
  after `n = -1` depending on what was cached.
- **wasm32 counts every object's references.** The freestanding runtime counted
  only native arrays and started new objects at zero, so a constructor cell
  another value still held could be rebuilt in place under it (a shared value
  silently changed), and a record's array field was copied by every set. Objects
  now start at one and are counted as natively; nothing is freed, the allocator
  still reclaims. `MARCH_WASM_ARRAY_RC` no longer changes anything. A record's
  array field set right after its last read is also released first natively
  (specs/progress/2026-11-30-record-array-set-in-place-everywhere.md).
- **`forge notebook serve` runs a notebook in its project.** It finds the nearest
  `forge.toml` at or above the notebook (before, only one in the notebook's own
  directory, creating one there when absent, so a notebook in a project's
  `examples/` got an empty manifest beside it). Cells can import the project's `lib/`
  and its dependencies, including registry dependencies (before, path and git
  only, and not the project's own `lib/`), with its dependency grants; use the
  toolchain the project pins; and run from the project root. The project's paths,
  grants and native code (`[[ffi]]` sources, linked libraries, Rust crates) reach
  the cells' REPL only, not the compile of the Scroll server.

### Changed

- **The REPL starts sooner on a new toolchain.** Its first start built the runtime
  library with one sequential compile and the compiled standard library at `-O1`
  before evaluating anything (most of a minute). The runtime's C files now compile
  in parallel, and with no compiled standard library cached the REPL compiles an
  unoptimized one for the session while an optimized build fills the cache in the
  background (`MARCH_JIT_PRELUDE_SYNC=1` restores the old order). `forge toolchain
  install` and `forge toolchain use` build both caches in the background, so the
  first REPL or notebook afterwards starts warm (`MARCH_TOOLCHAIN_NO_WARMUP=1`
  skips this).

### Fixed

- `from_json` and `from_json_events` now decode a derived type that holds another derived
  type, as a record field or a variant argument. The interpreter ran whichever type derived
  Json last and reported a bogus "missing field"; a compiled program failed to build with
  "ambiguous interface-method call to `from_json`".
- **`--target js`: dividing a Float by zero now stops with "division by zero"**, as the
  interpreter and native builds do. `x /. 0.0` printed `inf` (or `-inf`, `nan`) and the
  program went on. Code that relied on that on the JS target now stops.

- **`march check` no longer charges a nested module's impl method to the entry
  module.** A library with `impl Interface(T)` inside a module that declared the
  capability it used failed with "Module `LibCheck` uses `IO.Clock` but does not
  declare `needs IO.Clock`"; the violation, when there is one, now names the
  declaring module.
- **A module's own type named like another module's no longer leaks into that module's
  records** ([#1199](https://github.com/march-language/march/issues/1199)). With `type Table`
  in both `Main` and `Shapes`, `Shapes.Holder`'s `table : Table` field was read as
  `Main.Table` ("expected `{ table : Table }` but got `{ table : Table }`").

- **A record type no longer disappears behind another module's variant of the same name.**
  With `type Kind = { label : String }` in one module and `type Kind = Round | Square` in
  another, the record could not be used ("expected `Kind` but got `{ label : String }`"),
  including from modules nested inside its own, and `Geo.Kind` could mean the record. A
  `Geo.Round` value could also pass as the record: a program that then read a field built
  natively and printed garbage.

- **A generic local function no longer runs another type's code in programs
  with run-time authority frames.** When any function in a compiled program had
  a frame (a `restrict` block, or a function-level `needs` clause that reaches
  an actor spawn or a function value, in a dependency too), a generic function's
  self-recursive local helper could be left unspecialized: `HashMap.from_list`
  with `Int` keys ran the `String` key code and crashed in the string hash, and
  a smaller program failed to link (`use of undefined value '@hash'`).
- **The refinement checker proves tuple contracts it used to skip.** A tuple return
  refinement (`fn mk(x : Int) : {(Int, Int) | Tuple.first(_) == x}`) is now checked: proved,
  or reported as `return_refinement_violated`, and once proved it is a fact at every call.
  A tuple literal that names a variable (`need(x, (x, 0))`) now reaches a predicate that
  calls a function, and a call in a record field's refinement
  (`type Box = { v : {(Int, Int) | Tuple.first(_) > 0} }`) is checked at every construction.
  All three were skipped as unreflectable.

- **Compiled programs on Linux no longer abort when they free an object larger than
  1 GiB.** Freeing it printed `free(): invalid pointer` and killed the process, for
  example when a program dropped a model's weight matrix. The allocator places
  objects that large near the top of the address space on Linux, where March's
  check for which allocator owns a pointer did not look, so the object went to the
  C library's `free`. macOS was not affected.
- **A `let` at the REPL runs its right-hand side once.** Under the REPL JIT a simple
  `let` binding was compiled and run, then evaluated again by the interpreter to
  display it, so its effects happened twice: `let x = println("a")` printed `a`
  twice. The interpreter now runs a binding only when the JIT cannot compile it.
- **The REPL JIT runs library code that calls C.** A module compiled into a JIT
  session (typed at the prompt or imported) now declares its `extern` C functions,
  and the project's FFI shim is loaded for compiled fragments, so a library's BLAS
  binding works from the REPL and from Scroll notebook cells.
- **REPL JIT constructor tags stay consistent with the precompiled stdlib.** A
  type sharing a short name with a stdlib type (a module's `Chart` beside
  `Plot.Chart`), or a module emitted with only its own types, renumbered stdlib
  constructors in later fragments, so a value the stdlib built (a JsonStream
  event) failed to match. A session's collision set is now fixed when its stdlib
  prelude loads.
- **`MARCH_REPL_INTERP=0` selects the JIT.** Any value used to select the
  interpreter.
- **Interpreter FFI with more than one static library.** A project with two Rust
  `[[ffi.rust]]` crates (each bundling the Rust standard library) failed to link
  its interpreter FFI shim, so none of its externs ran; each archive now gets a
  shared library of its own.
- **The REPL no longer waits forever after a comment containing `do`.** Block
  depth ignores keywords in comments and string literals.
- **The REPL shows the type of a compiled binding it cannot safely print** (a
  model record holding native arrays) instead of crashing.
- **The REPL JIT can call a module typed at the prompt or imported.** Calling a
  function of a `mod` typed at the prompt, or of a module `import` loaded from
  `MARCH_LIB_PATH`, failed with `Unknown_callee` under the REPL JIT (both
  backends); only the interpreter (`MARCH_REPL_INTERP=1`) ran it. Such a module's
  function named like an interface method (`Chart.show(c)`) also ran the
  interface's method (`Show`) instead of the module's own function.

### Documentation

- Updated the capability reference, cookbook, audit, enforcement, and threat
  model pages for the checked IO APIs and runtime authority in 0.8.0.

## [0.8.0] - 2026-11-29

See the [0.8.0 upgrade guide](https://march-lang.org/docs/upgrading-to-0-8-0/)
for the capability migration, typed Vaults, and serialization changes.

### Fixed

- Named Vaults keep their element type until closed. A conflicting open,
  lookup, or namespace operation returns `ByVaultType`. Calls that create
  a named table need an inferred or annotated element type, including in the
  REPL. Pass a lambda with a concrete element type when a callback opens a Vault.
- An entry module's unqualified calls now resolve its imports the same way in
  compiled and interpreted code, including when the prelude defines the same name.
- JSON serialization escapes every control byte in object keys and string values.
- MessagePack decoding rejects signed and unsigned integers outside the `Int`
  range instead of wrapping them.

- WASM modules declare the runtime calls they reach, including native array
  access fallbacks supplied by an embedder.
- WASM extern declarations use the same scalar and pointer types as their
  call sites, so freestanding builds can link C functions with numeric arguments.

### Changed

- **Refinement checking no longer re-walks the standard library's function bodies.** Every
  compile used to check each stdlib function's refinements again only to drop the results
  (stdlib diagnostics are never shown); the checker now leaves those bodies out wherever
  nothing you see depends on them (hello world's front end about a third faster). Diagnostics,
  emitted code and hashes are unchanged; the report, audit, inference and hot-reload modes
  still walk everything. Fresh solver constants are now numbered per function, which changes
  refinement VC-cache keys once (a one-time cold VC cache), not any verdict.
- The WASM tracing heap skips repeated searches of free bins that cannot satisfy
  an allocation, speeding up workloads that leave many small free blocks.

- **`Cap(IO.*)` values are retired** (object capabilities, phase 7b). A function no longer
  receives its authority as an argument: it uses the current authority, which `main`'s
  `needs` clause asks for and each operation checks. A `Cap(IO.X)` type anywhere outside
  `main`'s parameters is now the error `cap_param_retired`; its fix deletes the parameter
  and the argument at each call in the same file (`forge fix` applies it). Proof
  capabilities (`Cap(Session.Live)`, `Cap(Actor.Introspect)`, a program's own) stay.
- **`fn main(c : Cap(IO.X))` is deprecated** for one release: it still asks for the same
  authority, with the warning `deprecated_main_cap`, whose fix rewrites it to
  `fn main() needs IO.X`. It will be removed in the next release.
- **`cap_narrow` and `root_cap` are gone.** Each is an error (`cap_narrow_retired`,
  `root_cap_reference`) everywhere, test blocks and the REPL included. To run code under
  less authority, use `restrict SCOPE do ... end`.
- **`--cap-sandbox` grants what `main`'s `needs` clause asks for**, as it granted what
  `main`'s `Cap` parameters named.
- **A realtime function's `needs` clause is checked like its parameters were.** A function
  taking `Tagged(_, Realtime)` cannot ask for `needs IO`, `needs Alloc` or `needs Panic`
  (`realtime_mixed`), as it could not take `Cap(IO)`, `Cap(Alloc)` or `Cap(Panic)`.
- **`mint_cap()` takes no argument.** A proof capability is minted with `mint_cap()`; the old
  `mint_cap(c)` is `mint_cap_invalid`, with a fix that drops the argument.
- **Choreography runners take no capabilities.** A role body is always
  `(Cap(Session.Live), Entry) -> Yield`: `role R needs ...` no longer adds `Cap(P)`
  parameters to it, `run_<Role>`, `host_<Role>` and `host_<Role>_or` no longer take a
  `Cap(IO)`, and the cluster fronts (`cluster_`, `offer_`, `initiate_`, their hosted forms)
  no longer take the grant. The grant is checked at compile time against everything the
  role's code reaches, as before. A topology pool's hook takes only the node, and the
  generated `main` requests `needs IO`.
- **`SessionNode.run`, `run_hosted` and `run_hosted_or` no longer take a `Cap(IO)`**, and
  `SessionNode.drain_epochs(soft_ms, hard_ms)` is a checked operation under `IO.Cluster`
  returning `Result((), CapError)`.
- **Capability diagnostics recommend `needs`.** `cap_grant` and `cap_grant_exceeded` suggest
  (and fix with) a `needs` clause on `main`, or a `needs` line when the module's is `main`'s
  request, instead of a `Cap` parameter; the old fix could produce `fn main(, ...)`.

- **Compiles lower only the standard-library functions the program can reach.** The
  native compile used to lower all ~4,200 stdlib module functions to the compiler's IR and
  then drop the ~4,100 the program never calls; it now lowers a function's body only when
  something reached names it (hello world: lowering takes about half as long). The
  generated program is byte-for-byte the same (CI compares the two over the whole IR
  corpus). `--disable-pass lazy-lower` turns it off.

- **`with_cap` is gone; tests mock with `mock` blocks** (object capabilities, phase 7).
  `with_cap`, and `cap_impl` / `cap_ops_empty` on an IO capability, are removed: write
  `mock IO.Console with { print_line: Some(f) } do ... end` instead (see Added).
  `cap_impl` on a program's own proof capabilities is unchanged.
- **`mock` is now a reserved word.** A program that names a function or variable `mock`
  must rename it.
- **The witness APIs are checked operations under capability kinds** (object
  capabilities, phase 7). `Actor.introspect()`, `Actor.debug()`, `Actor.pid_from_int(n)`,
  `Session.attach(ops)` and `ClusterNode.attach(ops)` no longer take a `Cap(IO)` (or
  `Cap(Actor.Introspect)`) argument and return `Result(_, CapError)`;
  `ClusterNode.start(cfg)` no longer takes the `Cap(IO)` and reports a refusal in its
  `String` error. The new kinds are `Actor.Introspect` and `Actor.Debug` (outside `IO`, so
  `needs IO` no longer covers inspecting other actors) and `IO.Cluster`; `main` requests
  them in its `needs` clause (`fn main() needs Actor.Introspect`). Write `Authority.must(Actor.introspect())` where you wrote
  `Actor.introspect(io)`.
- **Compiles are about another 0.2 s faster.** Four lookups in the front end that rescanned
  a whole list or file per item (a module's names per variable when lowering, a source file
  per function when hashing its text, the z3 lookup per proof obligation, the call graph per
  `@[lemma]`) now use a table built once (hello world: 1.32 s to 1.13 s before code
  generation). Diagnostics and generated code are unchanged.
- **Compiles are about another 0.27 s faster.** Functions the program cannot reach are now
  dropped before monomorphization instead of after closure conversion, so those passes see a
  few dozen functions on a small program instead of the whole standard library (hello world:
  1.38 s to 1.12 s before code generation). `--disable-pass dce-pre-mono` turns it off.
- **Compiles are about 0.3 s faster.** Lemma erasure collected the names the program
  mentions once per `@[lemma]` declaration, walking the whole program (stdlib included)
  each time; it now walks it once. What gets erased is unchanged.
- **Under dependency grants, a module name defined twice is an error.** With a grants file
  in effect, a module defined both by the app and a dependency, by two dependencies, or by a
  dependency and the standard library is `dep_module_conflict`, as is a granted library root
  inside the entry's source directory or inside another library directory; before, the first
  one found silently won, which would let a dependency's module run as the app's, ungranted.
  Builds without grants keep the old behaviour.
- **`--check-json` reports import-resolution errors.** An unresolved import (and
  `dep_module_conflict`) is now printed as a JSON diagnostic too; it went only to stderr.
- **`restrict` is now a reserved word** (it opens a `restrict ... do ... end` block; see
  Added). `SessionTheory.restrict` is renamed `SessionTheory.restrict_role`; any other program
  that names a function or variable `restrict` must rename it.
- **Freeing is fast past the first gigabyte of heap.** `free` decides whether a pointer
  belongs to March's allocator with an inline range check, which knew only mimalloc's first
  1 GiB arena; with a larger heap nearly every free fell through to
  `mi_is_in_heap_region`. The bounds of every arena are now cached the same way: on a
  4.5 GB, 500,000-citizen Ur city the simulation thread had spent about 23% of its time in
  that check.
- **Setting a native array kept in a record writes in place.** A function that reads an
  array field out of a record and sets it (`let lanes = r.lanes` ... `{ ..., lanes:
  NativeArray.set_int(lanes, i, v) }`) copied the whole array on every set: the record
  still held a second reference. The record is now released after its last read, so a
  record handed over whole leaves the array one reference and the set writes in place
  (Ur's lane updates: 1.67 s to 0.19 s on a 200,000-element array). The
  `{ r with lanes: set_int(r.lanes, ...) }` form still copies, since the update reads
  `r` after the set; read the fields out first.
- **`forge test FILE` runs only the files you name.** The compiled runner put all of
  `test/` on the library path, and the compiler loads every file there, so naming one
  test file compiled and ran the whole suite. Naming part of the suite now compiles
  just those files plus `test/`'s helper modules (any non-test `.march` file).
  `forge test` with no arguments, or naming every test file, runs the suite as before.

- **A Float `if` or `match` with a record field arm no longer allocates.** When one
  branch was a field read such as `event.progress`, compiled code boxed the result of
  every branch on the heap and freed it again at the join. The field read now counts
  as a plain Float, so nothing is boxed. A city builder's 100,000-citizen replay went
  from 28.1 to 30.4 frames per second. Programs behave the same.
- **Releasing a shared record no longer reads its fields.** A compiled record or tuple
  that owns heap values is released by a generated helper. That helper used to load
  every heap field before it decremented the reference count, even when other
  references remained and the fields were not needed. It now decrements first and
  reads the fields only when it held the last reference. On a 48-field record
  released 30 million times while still shared, the run takes about 25% less CPU
  time (`bench/wide_record_shared_drop.march`). Programs behave the same.
- **A function that only reads a record parameter no longer counts a reference to it.**
  In compiled code every record parameter used to be owned: the caller added a
  reference before the call and the function released it on return. A record
  parameter the function only reads is now borrowed, so neither happens. A function
  that keeps the record (returns it, stores it, captures it in a closure) or a
  recursive loop that builds a new record each iteration still owns it. Tuple
  parameters are unchanged. Programs behave the same.

### Added

- **Browser wasm32 builds support C FFI.** Forge reads C sources and Clang
  arguments from `[ffi]`. Use `inputs` to track headers in the build cache
  and `--wasm-tracing-heap` to link the host-driven allocator.

- Embedders using the WASM tracing heap can allocate pointer-free data with
  `march_wasm_heap_alloc_atomic`. The collector skips numeric payloads that
  might otherwise be mistaken for references.

- **Forge can link native bindings from dependencies.** A consumer can list
  direct or transitive package names under `[ffi] dependencies` to use their
  native sources and linker flags, including OS-specific selections.

- **Forge supports OS-specific C FFI tables.** Set `os = "macos"` or
  `os = "linux"` to select sources and linker flags for the build target.
- **Freestanding wasm32 embedders can use a March tracing heap.** Compile
  the runtime with `-DMARCH_WASM_TRACING_HEAP` and link `march_wasm_heap.c`.
  Pass retained roots at host safepoints to reclaim and reuse linear memory.

- **Freestanding wasm32 embedders can supply their own allocator.** Compile the
  runtime with `-DMARCH_WASM_EXTERNAL_ALLOC` and link an implementation of
  `march_alloc`. The default remains the bump allocator.
- **Zero-copy `NativeF32Arr` access in compiled C bindings.** Native kernels
  can borrow FP32 inputs and write directly into fresh March arrays.

- **A warning when a `Listener`'s last use is `Socket.local_port`.** A compiled program
  closes a handle right after the last line that mentions it, so a later connect to the
  listener's port is refused, while the interpreter keeps it open. The new
  `listener_closed_early` warning points at the call; the handles chapter of the
  capabilities reference explains it.
- **`mock` blocks for tests** (object capabilities, phase 7). In a test build (`march test`,
  `forge test`, `--test`), `mock SCOPE with HANDLER do ... end` sends the scope's
  interceptable IO operations to the handler record, whose literal names only the
  operations it overrides. A mock is part of the current authority, so closures, tasks,
  actors and supervisor restarts created inside keep it; it admits the operations it
  covers even when the test was not launched with them, while an operation it does not
  handle stays bound by the launch. `mock IO.Mut("name")` gives the tables it covers a
  private namespace, with an optional `open` hook to make an open fail. Mocks work the same
  in the interpreter, `--jit`, compiled code and JS; `with_cap` mocked only compiled test
  builds. New
  diagnostics `mock_outside_test`, `mock_scope_invalid` and `mock_handler_field`.
- **Scoped handles cannot leave their callback (object capabilities, phase 8b).**
  `File.with_open`, `File.with_open_write` and `Socket.with_connection` hand their callback a
  handle and close it when the callback returns. A callback that lets that handle out is now a
  build error, `capture_escape`, in every mode: returning it, or a function, record or task
  that holds it; storing it in a `Vault`; sending it to an actor; handing a function that
  captured it to a signal watcher; passing it to code the compiler cannot follow. Before, such
  a program built and failed later with `Err(Closed)`. Your own functions get the same check by
  writing `scoped` before a callback's parameter type (`body : scoped File.Handle -> r`);
  `scoped` stays an ordinary name everywhere else. See "Scoped handles" in the capabilities
  chapter, and `march --explain capture_escape`.
- **Capture sets (object capabilities, phase 8a).** The compiler now infers, for every
  function value and every value that holds one, what it can reach when called, and shows it:
  hover and `march-lsp query type` print `say : String -> () needs IO.Console` and
  `weather : Client needs IO.NetConnect("api.weather.com/v1/")`, and the new
  `march --dump-captures FILE` lists every function value in a file with its set and the reason
  for each element. A literal target gives a scoped element, a higher-order function is
  polymorphic in what its argument carries (`needs c1`), and a closure created inside a literal
  `restrict` or under a function's `needs` clause is narrowed by it. Nothing is written in
  source and nothing is rejected yet: this step is inference and display only, and it changes
  no generated code. See "Capture sets" in the capabilities chapter.

- **Dependency grants (object capabilities, phase 6).** A `grant` on a dependency in
  `forge.toml` limits what its code may do, as a scope list in `needs` syntax:
  `reader = { path = "deps/reader", grant = ['IO.FileRead("/srv/data")'] }`. Every function
  of the dependency's package then runs under its caller's authority intersected with the
  grant; `grant = []` grants nothing, and a dependency with no grant is unchanged. The
  compiler checks the code the program reaches in the package: a capability the grant lacks is
  `dep_grant_exceeded`, naming the dependency, the `forge.toml` line and the call chain, and
  under a scoped grant a literal host, path or name outside it is `dep_grant_scope`. What it
  cannot see (a computed target, a function value) is refused at run time,
  `refused by the grant to package reader (IO.FileRead("/srv/data"))` (`ByGrant`). Callbacks
  the app passes in keep the app's authority; closures, tasks and actors the dependency hands
  back keep its narrowed one; a dependency it calls runs under its grant too; its module-level
  code runs under the grant, as do the interface default bodies it declares, whichever impl
  inherits them. An `extern` the package can reach needs `IO.Foreign` in the grant, reached or
  not, and C reached under a grant without it at run time is refused (a panic). Every runtime
  (interpreter, `--jit`, the REPL, compiled, `--target js`) behaves the same. A call into a
  package under a scoped grant costs about 16 ns; under an unscoped grant the compiler drops
  the frame where its proof suffices, and calls inside the package cost nothing
  (`bench/grant_enter*.march`). Only the root project's `forge.toml` grants. See
  [Capabilities](docs/capabilities.md#dep-grants).
- **`--dep-grants FILE` / `MARCH_DEP_GRANTS`.** Dependency grants without forge: a file with
  one package per line (name, absolute library root, `manifest:line`, scope text, separated by
  tabs), read by `march FILE`, `--check`, `--compile`, `--jit`, `march repl`, `march test`,
  `march caps` and `march dap`; the flag wins over the variable. forge writes it as
  `.forge/dep-grants-<hash>` when a dependency has a grant (`forge clean` removes old ones). A
  malformed grant, a relative or off-path root, or a file under a granted root that is a
  symlink to code elsewhere is `dep_grant_invalid`. `march repl FILE` refuses to load an entry
  that breaks its grants.
- **`forge audit` and `forge.caps.lock` show grants.** The audit prints each dependency's grant
  beside its capabilities, or `no grant`, and a grant written in a dependency's own
  `forge.toml` as "not applied". `forge audit --record` writes grants into `forge.caps.lock`;
  a grant widened or removed since then is an escalation and fails the audit, while one
  narrowed or newly added is reported and does not. See
  [Capability audit](docs/capability-audit.md#auditing-grants).
- **`restrict` blocks and `Scope` values (object capabilities, phase 5).**
  `restrict IO.Console, IO.FileRead("/srv/") do ... end` runs a block, and everything it
  reaches, under the intersection of the current authority and the listed scopes; nested
  blocks narrow further and nothing inside can widen it. Any code may restrict itself. A
  refusal names the block: `refused by the restrict at report.march:14 (...)`
  (`ByRestrict(where)`). When the scopes are written out, the compiler also checks the block's
  reach by kind, like a function `needs` clause (new error `cap_restrict`), and a block whose
  scopes carry no path or host and which calls no function value or spawn costs nothing at run
  time. A scope is also a value: `IO.Console + IO.FileRead("/srv/")` is a `Scope` (`+` is the
  union), and a scope expression with a computed argument, `IO.FileRead(dir)`, is a
  `Result(Scope, ScopeError)` that rejects a `..` segment or a malformed host when it is
  built. Functions, tasks and actors made inside a block keep its authority after it ends.
  Every runtime (interpreter, `--jit`, the REPL, compiled, `--target js`) behaves the same.
  Entering a block with a scoped literal costs about 13 ns, one over a computed `Scope` about
  0.4 µs (`bench/restrict_enter*.march`). See
  [Capabilities](docs/capabilities.md#restrict).
- **Run-time authority (object capabilities, phase 4).** Every capability operation is now
  also checked while the program runs, against the authority in force, in the interpreter,
  `--jit`, the REPL, compiled binaries and `--target js` alike. A refusal is the operation's
  `Err(CapError(...))`, naming the innermost limit that refused it (`ByLaunch` or
  `ByFnNeeds(f)`) and that limit's scopes. A function value keeps the authority it was made
  under wherever it is called; a value made by module-level code runs under its caller's.
  An actor or task keeps its spawner's authority for life, and a supervisor restarts a child
  under the authority of its first spawn. A program with no grant, no scoped request and no
  scoped function pays two global loads per operation and one call at launch; a check that
  walks the layers costs well under a microsecond; in a program with scoped functions, a
  captured call costs a few nanoseconds and entering a scoped function about 15 ns. A panic
  caught by `try_finally`, a property or a test puts back the authority that was in force
  where it was caught. Not yet covered: authority across nodes, and the `IO.Registry`
  operations (`Actor.register`, `unregister`, `whereis`, `registered`), which are checked
  at compile time only. See
  [Capabilities](docs/capabilities.md#run-time-authority).
- **`--grant` / `MARCH_GRANT` narrow what one run may do.** `MARCH_GRANT='IO.Console,
  IO.FileRead("/srv/")' ./prog`, `march --grant ... file.march`, `march repl --grant ...` and
  `forge run --grant ...` start the program with that scope list instead of `main`'s full
  request. A grant that does not parse, or that grants anything `main` does not request, is a
  launch error: one line on stderr (`march: MARCH_GRANT grants IO.FileRead, which main does
  not request (main requests: IO.Console)`) and exit status 2, before any of the program runs.
  `()` grants nothing; an empty `MARCH_GRANT` is unset.
- **`march repl FILE --grant G`.** The REPL with a preloaded file now takes `--grant`, which
  narrows its launch as it already did without a file; it used to be read as a second file.
- **Scoped function `needs`.** `fn read_conf(name : String) : String needs
  IO.FileRead("/etc/myapp/") do ... end` limits everything the function reaches to those
  paths (hosts, names) while it runs: `read_conf("../passwd")` is refused by `read_conf`'s
  needs. Limits nest and intersect with the launch grant. The compiler checks the clause's
  kinds; its scopes are checked at run time.

- **Warnings for logical races.** March has no memory-level data races, but two kinds
  of race survive above the memory model, and the checker now names them:
  - `vault_check_then_act`: a function reads a Vault key and then writes it based on
    what it read (`let n = Vault.get_or(t, k, 0)` then `Vault.set(t, k, n + 1)`, or
    `if Vault.has(t, k) do ... else Vault.set(t, k, v) end`). Another writer can change
    the key in between, and its update is lost. The warning points at the write, labels
    the read, and names the atomic form: `Vault.incr`, `Vault.put_new` or
    `Vault.push_capped`, or an actor. `@[no_warn_race]` on a function silences it.
  - `parallel_shared_write`: a function passed to `List.pmap`, `Parallel.pmap` or the
    rest of the parallel family writes the same Vault key on every call.
  - `parallel_output_order`: such a function prints, so its lines come out in whatever
    order the calls ran.
  - Both parallel checks follow calls into helpers in the same module. Other I/O inside
    a parallel call (an HTTP request per element) draws nothing.
  - `Vault.update`'s documentation now says it is not atomic: it reads, runs the function
    without the lock, then writes.
- **Syntax mistakes from other languages get their own messages, most with a fix:**
  - braces for a block (`fn f() {`): replaced with `do` ... `end`;
  - a leading `|` before a type's first variant: removed;
  - `-> Int` for a return type: replaced with `: Int`;
  - `def` / `defp` / `function` / `func` / `fun`: replaced with `fn` (or `pfn`);
  - a trailing comma in a call or list: removed;
  - an operator with nothing on its right, reported at the operator rather than at the
    next line's `end`;
  - an unclosed `(` or `[`, reported where it opens, with a fix that closes it at the end
    of that line when that balances it;
  - an unterminated string, reported where it starts rather than at the end of the file.
    The suggested close-quote is offered as a guess, since a string may span lines.
  - `return x`: March has no `return`; the fix deletes the word.
  - `"total: " + n`: a note says strings are joined with `++`, and the follow-on operand
    mismatch is no longer reported.
- **Errors point at the code you wrote, not the desugared form:**
  - "argument #N of a function call" now names the callee and its parameter:
    "argument #2 of `Option.unwrap_or`, its parameter `default`". A piped value is
    "the value piped into `f`", and the other arguments are numbered as written.
  - a `let?` block whose value has the wrong type is reported at the expression that
    produces the value, not the `let?` line.
  - the result-type mismatch that follows from a callback taking the wrong number of
    arguments is no longer reported beside the arity error.
- **`forge deploy hot --drop Actor.field`.** Lets a hot deploy discard a removed state field
  that nothing reads, which otherwise refuses the deploy. The consent is built into the
  patch's signed schemas, so the server's audit log records the dropped fields; a `--drop`
  the build does not use aborts the deploy. The compiler flag is `--hcr-drop`.
- **A state field that looks renamed gets the `migrate` clause proposed.** When a deploy
  removes one field and adds one of the same type, the build warns
  (`migrate_rename_suggested`) with the clause as a fix. It is a guess, so plain
  `forge fix` never applies it; `forge fix --only migrate_rename_suggested` (or the editor)
  does. `forge fix --only CODE` now works in a project too, and naming a code applies that
  code's guessed fixes.
- **Rename or convert actor state fields in one hot deploy.** A `migrate old -> { total:
  old.count }` clause after an actor's `init` says what moves; the compiler writes the rest of
  `<actor>_migrate_state` (kept fields copied, new ones from `init`). A bare copy keeps the
  running version's refinement, so an unchanged one needs no proof; any other expression is
  checked like a written migration. A rename also gets its reverse derived and proved, so
  redeploying the old source copies the value back. A removed field is dropped only when the
  clause reads it.
- **Derived rollbacks for hot deploys.** When the compiler derives a `migrate_state` because
  an actor's state only gained fields, it now derives the reverse `<actor>_rollback_state`
  too (copy back the old fields, drop the added ones) and proves the round trip. Rolling
  back is then free: redeploying the old source gets its migration derived as that proved
  rollback, where before a removed field always needed a hand-written migration.
  `forge hot-reload check` shows `rollback round trip (derived)` and
  `migrate_state (derived rollback)`.
- **Laws for `Tuple`, `Duration`, `Queue` and `Deque`.** 23 proved lemmas: `Tuple.swap_swap`,
  `Tuple.len_zip` and the `first`/`second`/`make` laws; `Duration.add_comm`, `add_assoc`,
  `subtract_add`, `to_milliseconds_add`, `unit_steps` (a minute is 60 seconds, and so on) and
  two `compare` laws; and `size` laws for `Queue` and `Deque` (each push adds one, `is_empty`
  is size 0, a queue's size is the length of its list).
- **`Math` Float functions state what they return.** `Math.min_float`, `Math.max_float` and
  `Math.clamp_float` carry return types that hold unless an argument is NaN, so a caller
  passing non-NaN values gets the bound without a call, and `Math` has new proved lemmas
  `min_float_comm`, `max_float_comm`, `clamp_float_within`, `abs_idem`, `abs_nonneg` and
  `sqrt_neg_nan`.
- **16 more proved laws in the standard library.** `List` (`drop_last_snoc`:
  `drop_last(append(xs, [x])) == xs`, `len_drop_last`, `is_empty_len`, `head_opt_nth_opt`,
  `head_opt_append`), `Option` (`zip_is_some`, `is_none_not_some`, `len_to_list`,
  `to_list_is_some`), `Result` (`is_err_not_ok`) and `Math` (`min_int_comm`,
  `max_int_comm`, `min_plus_max`, `clamp_int_within`, `clamp_int_idem`). Call one before a contract that needs its
  fact; like every lemma they are erased before the program runs.
- **Float laws can be proved, and a contract can say "not NaN".** A function's Float
  operations (`+.`, `-.`, `*.`, `/.`, `<`, `<=`, `>`, `>=`) now mean exactly what the program
  computes (IEEE-754 binary64, round to nearest even) when the refinement checker reasons about
  it, so a lemma such as `min_f(a, b) <= a` proves. New predicate words `is_nan(x)`,
  `is_infinite(x)` and `is_finite(x)` (and the builtins `float_is_nan`/`float_is_infinite`)
  state the hypothesis most Float laws need: `fn f(x : {Float | !is_nan(_)})`.
- **Handles do not cross nodes.** A message type that holds a resource handle (`File.Handle`,
  `File.Dir`, `Socket`, `Listener`, `Process`, `UdpSocket`, `TlsConn`, `TlsCtx`, `WsSocket`) at
  any depth is a compile-time error naming the handle: "`Socket` cannot be sent to another node:
  a handle names a resource on this node" (`handle_not_sendable`), at the `derive Json`, at a
  `Node.send` or `Node.enqueue`, and at an `@[remote]` handler. `derive Json` over a handle used
  to be accepted, with an encoder that could not work; a send of such a type said only that a
  JSON codec was missing.
- **Name scopes on `IO.Mut` and `IO.Registry`.** `needs IO.Mut("sessions")` and
  `needs IO.Registry("logger", prefix("worker."))` narrow a capability to some names: a
  `Vault.new`/`Vault.open`/`Vault.whereis` or `Actor.register`/`unregister`/`whereis` call
  with a literal name outside the scope fails to compile (`cap_scope_violation`), as does a
  computed name in a scoped module and `Actor.registered` under a scoped `IO.Registry`.
  `Vault.ns_*`, `Config.new_store` and calls through an `alias` are judged too, and a nested
  module may narrow its parent's name scope but not widen it.
  `prefix(w)`, `name(...)`, `methods("get")`, a `;` in a scope string and an empty first
  string before more are now refused, so each scope has one spelling and `march --fmt`
  prints it back unchanged.
- **`needs` scopes take several names and string-valued options.** `needs IO.Mut("a", "b")`
  and `needs IO.Registry("logger", prefix("worker."))` now parse, in the compiler, the formatter
  and the tree-sitter grammar. No capability uses the new forms yet.
- **`Task.poll(t)` (builtin `task_poll`) checks a task without waiting.** It answers `None`
  while the task is still running and `Some(r)` once it has finished, `r` being exactly
  what `Task.await(t)` answers (`Ok(value)`, or `Err(reason)` for a cancelled task). It
  never waits and never runs the task on the caller's thread; in compiled code a poll of a
  running task is one atomic load with no allocation and no reference-count traffic, so a
  frame loop can poll hundreds of tasks every frame. A finished task can be polled or
  awaited again and gives the same answer. The interpreter runs a task to completion when
  it is spawned, so there `Task.poll` always answers `Some`.
- **`forge search` finds a function by its qualified name, or by the builtin it wraps.**
  `forge search Task.await` and `forge search task_await` both find `Task.await`; before,
  only the bare name `await` matched.
- **`@[deprecated("use X instead")]` marks a function as deprecated.** Every use of it from
  outside the module that declares it gets a warning with the code `deprecated` and the
  message; the program still compiles and the exit status does not change. Uses inside the
  declaring module do not warn. The language server tags the diagnostic `Deprecated`, so
  editors strike the name through. `march --explain deprecated` has the details. The
  attribute marks functions only for now: on a `type` or a `mod` it is a parse error that
  says so.
- **`File.Handle`: open, read, write, seek and close a file through a handle.**
  `File.open(path)` (reads, `IO.FileRead`) and `File.open_write(path, File.Truncate | File.Append)`
  (writes, creates the file, `IO.FileWrite`) return `Result(Result(File.Handle, FileError), CapError)`;
  `File.read_line`, `File.read_chunk`, `File.write_to`, `File.seek` and `File.close` use it.
  The handle is a reference-counted box: every use after `close` returns the new
  `Err(Closed)` (a second `close` too), and a handle dropped without `close` is closed
  when its last reference goes. `File.with_open` / `File.with_open_write` close it when the
  callback returns or panics. `FileError` now derives `Eq`. `with_lines`, `with_chunks`,
  `each_line` and `each_chunk` keep their signatures and use a handle internally.
- **`File.Dir`: authority over one directory's subtree.** `File.open_dir(path)`
  (`IO.FileRead`) and `File.open_dir_write(path)` (`IO.FileWrite`) are checked capability
  operations on `path` and return `Result(Result(File.Dir, FileError), CapError)` (wrap a
  call in `Authority.must` to panic on a refusal); the uses of a `File.Dir` below take the
  handle and need no capability.
  `File.open_in(d, rel)`, `File.open_write_in(d, rel, mode)` and `File.list_in(d, rel)` open
  and list beneath it and refuse a path that leaves it with the new `FileError`
  `Escapes(rel)` (empty, `.`, absolute, or climbing out with `..`). `File.close_dir` closes
  it; later uses return `Err(Closed)`, while handles already opened through it keep working.
  Linux resolves through `openat2(RESOLVE_BENEATH)` and follows a symlink that stays
  inside the directory. **On macOS every symlink beneath a directory handle is refused**
  (`Escapes`), even one that stays inside: the check is best effort there.
- **Path scopes on network access.** `needs IO.NetConnect("api.example.com/v1/weather/",
  methods(get))` limits a module to a path prefix on a host, matched by whole segment
  (`/v1/weather/` admits `/v1/weather/today`, not `/v1/weatherman`; the query never
  counts). A path with `.`/`..` segments, `//`, a backslash or a percent-encoded `.`, `/`
  or backslash is refused rather than normalized. Literal paths are checked at compile time;
  every request a scoped module sends is checked at run time (`HttpClient.PathRefused`,
  `HttpTransport.Refused`). The scope matcher is now public in `Http`
  (`scope_check_request`, `scope_permits_request`, `scope_path_ok`).
- **Handler guarantees: `on Msg(…) ensures P do … end`.** A handler can state how one message
  changes the actor's state, with `old(e)` for the state the message arrived with:
  `on Deposit(n : {Int | _ > 0}) ensures state.balance == old(state.balance) + n do`. Each
  guarantee is proved per handler on every build (the `@invariant` assumed of the incoming state);
  a handler that can break it is an error showing the incoming state, the arguments and the state
  the handler returns, and `march --check --guarantees` lists each one beside the invariant.
  `old` anywhere else in a refinement is the new `old_misuse` error; `ensures` and `old` remain
  ordinary names outside a handler header and its guarantee.
- **HTTPS for `HttpServer`.** `HttpServer.tls(server, TlsFiles(cert, key))` (or `TlsPem`)
  serves HTTP/1.1 over TLS on both server modes, with `wss://` through the unchanged
  `WebSocket` API. Certificates rotate without a restart: `TlsFiles` are re-read every
  `tls_poll_interval` seconds (default 60) and `HttpServer.reload_tls(src)` installs a pair on
  demand; a pair that doesn't load, doesn't match or has expired is refused and the current
  one stays. `tls_wait_for_cert` starts without a certificate so the first one can be obtained
  through the server itself. `plain_listener(server, port, plugs)` serves a second, plain-HTTP
  port from the same `listen`, with `redirect_to_https`, `HttpAcme.webroot` (certbot
  `--webroot`) and `acme_responder` as plugs for it; `scheme(conn)` says which one a request came in on.
  New timeouts `tls_handshake_timeout`, `header_timeout` and `progress_timeout`. Needs a
  compiled build. Deployment notes: `specs/features/http-and-networking.md`, and
  `examples/https_hello.march`.

- **Path scopes on network access.** `needs IO.NetConnect("api.example.com/v1/weather/",
  methods(get))` limits a module to a path prefix on a host, matched by whole segment
  (`/v1/weather/` admits `/v1/weather/today`, not `/v1/weatherman`; the query never
  counts). A path with `.`/`..` segments, `//`, a backslash or a percent-encoded `.`, `/`
  or backslash is refused rather than normalized. Literal paths are checked at compile time;
  every request a scoped module sends is checked at run time (`HttpClient.PathRefused`,
  `HttpTransport.Refused`). The scope matcher is now public in `Http`
  (`scope_check_request`, `scope_permits_request`, `scope_path_ok`).
- **`Set`'s `empty`, `singleton`, `insert`, `union`, `to_list` and `from_list` are proved.**
  Their `elts` contracts are now checked against the hash trie instead of assumed; they trust one
  law, that the comparator is a strict total order agreeing with `==`. A module can say what
  `elts` (or `keys`) means for its own datatype with `@[abstraction(elts)]` on a `@[measure]`;
  callers elsewhere keep proving through the contracts as before. The refinement checker also
  learned what the proofs needed: a `Nil`/`Cons` match arm states the list's elements,
  `if f(args)` uses `f`'s `Bool` contract, a `panic(..)` arm satisfies a return contract, a
  `Cons(x, xs)` result in an `if` branch reflects, and mutually recursive functions get their
  induction hypotheses.
- **Host and method scopes on network access.** `needs IO.NetConnect("api.example.com",
  methods(get, post))` limits a module, and everything it reaches, to the hosts and HTTP
  methods it names; `no_redirects` refuses redirects. Checked at compile time and
  fail-closed: a destination the compiler cannot see is refused (`cap_host_scope`,
  `cap_host_unproven`). Redirects and request-step rewrites are checked at run time by
  `HttpClient` (`OutOfScope`, `MethodRefused`, `RedirectRefused`). A helper that takes
  the URL as a parameter marks it `@[net_dest(url)]`. See "Host and method scopes" in the
  [capabilities reference](docs/capabilities.md).

- **An actor's `@invariant` is checked on every build.** The state `init` builds must
  satisfy it, and every handler must preserve it, given an incoming `state` that satisfies
  it and the handler's parameter refinements. A handler that can break it is an error naming
  the actor, the handler and the breaking state (`` `Counter`'s handler `Dec` does not
  preserve its `@invariant`. ``). Before, `@invariant(count <= limit)` over
  `init { count: 50, limit: 10 }` built with no diagnostic: the predicate was only read
  across a hot deploy. The invariant may call the program's own functions
  (`@invariant(not_137(count))`), unfolded as in any contract. `march --check --guarantees`
  now reports it `proved`, `violated` or `not proved` instead of `not checked`.

- **`@compat(simulation)`: prove a hot deploy doesn't care which side handles a message.**
  A `--hot-reload` build records the actor's handler bodies in its schema sidecar; the next
  build proves, per message, that handling on the deployed code then migrating equals
  migrating then handling on the new code, or refuses with the state and message that tell
  them apart. Handlers that call the program's own functions, use `match`, or a deploy that
  changes the message type are reported `not checked`. `march --check --guarantees` adds a
  `simulation` line.

- **Rollback round trip for hot deploys.** Declare `<actor>_rollback_state` beside
  `<actor>_migrate_state` and every build proves
  `<actor>_rollback_state(<actor>_migrate_state(old)) == old`, or refuses the build with the
  old state the rollback loses. `march --check --guarantees` adds a `rollback round trip`
  line. Migration functions written over anonymous records are now usable in contracts and
  lemmas (they reflect).

- **Hot reload: an old message survives two message-type changes.** A message sent in an
  actor's old format and received after two or more deploys that each changed the actor's
  message type is now converted through each deploy's `migrate_msg` in turn, oldest first,
  and handled. Before, it was dropped whenever more than one such deploy lay in between. It
  is still dropped and counted when a deploy in between has no `migrate_msg` or one returns
  `None`, and the drop reason a remote sender gets names which link it was.

- **Hot deploys refuse a moved actor-message tag.** Each handler's constructor tag is now
  recorded in `.schemas.json` (`"tag"`, also on `migrate_msg_from`), and `forge deploy hot`
  and `march --check-migration` compare it with the running version's for every
  constructor both name. Tags are a hash of the qualified constructor name, but a hash
  collision makes one probe to the next slot, which can move it between builds; a moved
  tag would make queued messages misread, so the deploy is refused with the actor,
  constructor and both tags. A running version from before tags were recorded is reported
  as not compared, never silently passed.

- **Refinement aliases, with value parameters.** `type Pos = {Int | _ > 0}` and
  `type Vec(a, n : Int) = {List(a) | len(_) == n}` name a refinement; each use (`Vec(Int, n)`,
  `Vec(Int, 3)`, `Vec(Int, n + 1)`) is the refinement with its arguments substituted, in
  parameters, results, element types, record fields, `let` annotations and actor messages. A
  violation names the alias as written (`refinement violation: expected Vec(Int, n)`). A value
  used as a type, or the reverse, is the new
  [`alias_kind_mismatch`](docs/errors/alias_kind_mismatch.md). Before this, `type X = {T | p}`
  was a syntax error. See "Refinement aliases" in the
  [refinement types reference](docs/refinement-types.md).
- **Ghost code.** `ghost s : T` parameters, `ghost let` bindings and `ghost fn` functions
  carry values only a proof needs (a search tree's bounds, an abstraction), are checked by the
  refinement checker, and are removed before the program runs: the compiled program is the one
  without them. A ghost value may appear only in refinements, ghost arguments, lemma arguments,
  proof hints and other ghost code; anything that would let the running program depend on one
  is [`ghost_in_runtime`](docs/errors/ghost_in_runtime.md), and ghost code the compiler cannot
  safely remove is [`ghost_misuse`](docs/errors/ghost_misuse.md). A `ghost fn` must be reflected
  (pure, total, terminating). `ghost` stays an ordinary name everywhere else. See "Ghost code"
  in the [lemmas guide](docs/lemmas.md).
- **Tuples in refinement predicates.** A tuple-typed parameter can be refined
  (`{(Int, Int) | _ == a}`), compared in a guard (`if p == q`), written as a literal in a
  predicate (`_ == (1, 2)`) and used in a lemma (`Tuple.swap(Tuple.swap(p)) == p`). Before, a
  tuple refinement was silently not checked, and a tuple in a predicate was an unchecked skip.

- **Bounded predicates:** `forall` and `exists` over half-open integer ranges,
  `elts` and `keys`, with logical `nth` indexing, domain-wide indexing checks,
  and checked existential candidates. Integer insertion-sort is included as a
  verification fixture; existing public sorting implementations are unchanged.

- **Proof hints: `assert P by …`, `calc`, `reveal` and `with fuel`.** `assert P by hint` proves
  `P` with a lemma call (or a `do … end` block of them) whose facts stay inside the hint, then
  gives the code after it only `P`. A `calc do … end` chain proves each step on its own and
  reports a step that does not follow by its number (`calc step 2`). `reveal f` lets the rest of a
  block use an `@[opaque]` function's definition, and `with fuel(f, N) do … end` raises one
  function's unfolding depth for the checks inside only. All four are checked by the compiler
  and erased; nothing about a running program changes. `calc` and `reveal` are keywords only
  in these statements (`calc do`, `reveal f`), so code that names something `calc` or `reveal`
  keeps working.
- **A warning when a predicate means the built-in, not your function.** Inside a refinement
  predicate, `len`, `elts`, `keys` and `is_<Ctor>` always have their built-in meaning. When your
  own function of that name is in scope, the checker now says so
  (`predicate_vocabulary_shadowed`) instead of silently using the built-in.
- **Every compiler fix now has a tier, and `forge fix` applies only the safe ones.** In
  `march --check-json`, a fix's `applicability` is `machine-applicable`,
  `has-placeholders` or `maybe-incorrect`. Before printing a machine-applicable fix,
  `--check-json` applies it to a copy of the file and checks the copy. Unless its own
  error went away and nothing new appeared, the fix is printed as `maybe-incorrect`.
  `forge fix` applies only machine-applicable fixes, and the language server marks only
  those as the preferred quick fix, after re-checking each one on a copy of the buffer.
  The others are labelled "a guess: check it" or "fill in the placeholder".
- **`march --check` shows each fix under its error,** as the lines it changes
  (`4 - old`, `4 + new`), headed by its tier. Until now only `--check-json`, the editor
  and `forge fix` saw fixes.
- **More errors come with a fix:**
  - an unknown name, qualified name, constructor or record field, when the message
    suggests exactly one replacement (a guess when another candidate is as close);
  - a missing JSON codec: `derive Json for T` after `T`'s declaration;
  - a type annotation on `let?` / `let*`: it is removed;
  - a non-exhaustive `match`: the missing arm, with a `todo(...)` body to replace.

  In the error corpus, 138 of 414 programs now carry a fix (up from 123), and 132 of them
  have a machine-applicable one.
- **`Actor.Theory`: the mailbox's promises, proved on a model and tested against the
  runtime.** A new stdlib module models an actor's mailbox and proves, once, that one sender's
  messages arrive in the order sent (whatever other senders, a hot-deploy hold, a stash or a
  call waiting inside a handler do), that a late reply never answers a later `Actor.call`, and
  that a monitor's `Down` is never dropped by a full mailbox and is delivered at most once. A
  native fixture checks the runtime's receive order against the model.
  `march --check --guarantees` now reports the runtime's laws as `proved (model) · tested
  (runtime)` or `proved (model)` instead of `assumed`. See the actors chapter, "What is
  proved about the mailbox".
- **Record-typed variables in refinement predicates.** A lemma's theorem can read its record
  parameter's fields (`px(p) == p.x + p.y` over `p : Pt`), a precondition can name another
  parameter's field (`n : {Int | _ > p.x}`), a record passed to a record-refined parameter is
  checked (including a reflected call that returns one, `need_x(bump(p))`), and a return type
  can relate the result to a record parameter (`{Int | _ == p.x}`, `{Pt | _.x == p.y}`). A
  record literal in a predicate is typed by its field names when exactly one record has them,
  and reports print it as written instead of `<predicate>`.

- **Stdlib laws for `List.sum_int` and `List.product_int`, and a result type on `List.length`.**
  `List.sum_int_append(xs, ys)` proves `sum_int(append(xs, ys)) == sum_int(xs) + sum_int(ys)`,
  `List.sum_int_reverse(xs)` proves `sum_int(reverse(xs)) == sum_int(xs)`, and
  `product_int_append` / `product_int_reverse` do the same for products. `List.length(xs)` now
  has the proved type `{Int | _ == len(xs)}`. The loops of `length`, `sum_int`, `product_int`,
  `minimum_int` and `maximum_int` moved to private top-level functions so the laws can name
  them; what they compute is unchanged.

- **Protocols are proved deadlock-free.** `Session.Theory` now proves, once, that a
  protocol's projections are pairwise dual for any two roles (`pairwise`), run together take
  every step of the protocol and all finish (`projections_compose`), and can always take the next step
  (`progress`), for loop-free, crash-free protocols whose choices tell every role that needs
  it. `march --check --guarantees` labels such a protocol's pairwise duality and deadlock
  freedom `proved (spec) · validated (compiler)` once its projections are validated, and says
  why not otherwise (`a loop`, …). See the choreography chapter, "What is proved about a
  protocol".
- **`Session.Theory`: what a protocol means, as March code, with proved laws.** A new stdlib
  module holds protocols (`SessionGlobal`) and each role's part (`SessionLocal`), projection, duality, and
  lemmas proved once: duality is an involution, and a two-role protocol's projections are
  dual. The compiler checks both of its own projectors against `Session.Theory.project` for
  every protocol you write, by running it in the interpreter: `march --check --guarantees`
  labels a protocol's projection `proved (spec) · validated (compiler)` when they agree, and
  `march --validate-projections FILE` lists every role. See the choreography chapter,
  "What is proved about a protocol".
- **`forge hot-reload check` / `march --check --guarantees` say what a build guarantees.**
  One block per actor and protocol, each line labelled `proved`, `violated`, `not proved`,
  `not checked`, `checked (compiler)` or `assumed`, with what it rests on: state refinements,
  `@invariant`, handler contracts, `migrate_state` (derived or written, against the deployed
  build when there is one), `migrate_msg`, protocol projection and deadlock freedom, and the
  runtime. It changes no verdict. Two gaps are labelled `not checked` rather than left
  silent: `@invariant` is not checked on `init` or handler results, and no proof covers a
  protocol's deadlock freedom. See docs/hot-code-reload.md, "What a build guarantees".
- **`--refine-infer` proposes a relation a function keeps from its argument to its result.**
  For `bump(a : Assoc(Int, Int)) : Assoc(Int, Int)`, which adds 1 to each value, a caller
  that needs `Assoc({x : Int | true}, {y : Int | y > x})` gets the type proposed on both the
  parameter and the result, checked as one step and written as two edits.
- **`--refine-infer-module M`** limits inference to one module (standard library or yours),
  with progress lines on stderr. `scripts/refine-infer-stdlib-sweep.sh` uses it to run
  inference over the whole standard library one module at a time, in parallel: 98 seconds
  instead of 48 minutes.
- **Adding a field to an actor's state no longer needs a `migrate_state`.** When a build
  knows the running version's schema (forge's `.schemas.json.prev`, or `--hcr-baseline`) and
  an actor's state only gained fields whose `init` values are constants, the compiler writes
  the migration: kept fields are copied, new ones take their `init` value. It is checked like
  a written one, including on the live state before `ACTIVATE`, and `forge deploy hot` says
  `migrate_state derived from the running version's state (adds history from init)`. A
  removed or retyped field, or an `init` value that reads an `init` parameter, still needs a
  written migration, and the refusal now says which. If a kept field's refinement was also
  tightened, the error points at that field with the running state that breaks it. See
  docs/hot-code-reload.md, "Derived migrations".
- **A failing test reads like a compile error.** A failed `assert`, `Check.all` property or
  panicking test body now prints a `-- TEST FAILURE --` report with the line under a caret,
  the same under `march test` and `forge test` (compiled). For `assert (a == b)` it labels
  both sides by their source text and marks the first difference: the element, field or
  argument, a list length mismatch, or a string's first differing character. A long value
  is elided to the path to the difference (`[…, 170, …]`). A failing property shows the run,
  the shrunk input by the property's parameter name (`xs = [0, 1]`; `a = 39`, `b = 11` for
  a `match`ed tuple), why it failed (with the inner assertion's report) and the seed to
  replay. Before, compiled tests printed only `assertion failed`. The `FAIL: "name"` lines,
  the summary lines and exit codes are unchanged.
- `march --why-copies FILE` lists each place in your code where a function builds a new copy
  of a list or tree instead of reusing it in place, because the value is still shared: used
  again afterwards, also passed to the enclosing call, or captured by a closure. Each is a
  `copy_shared` warning naming the call, the value and the reason, and when moving the later
  use above the call is safe (its only later use, no side effects), it carries that move as a
  fix for `forge fix`. `--why-copies-json` prints the same as NDJSON. Opt-in; stops before code
  generation. On a 200,000-element list, making the map the last use cut peak memory from 29 MB
  to 10 MB.

- **Protocol errors draw the conversation so far.** A role body that takes a step out of
  order (`protocol_step_order`), calls another role's step (`protocol_wrong_role`), uses a
  `Chan`/`MPST` channel at the wrong step (`session_state_mismatch`), or takes a step on a
  state it already closed (`linear_used_twice`) now shows the protocol's steps up to that
  point, with the role's own steps marked `done`, the step it must take next, and the one
  it tried; a `loop` is drawn as one round and a `choose` as the branch taken, naming the
  others. Long conversations keep three steps of context each way. `--check-json` carries
  the diagram as a note.
- **Refinement errors show the failing case and what it does.** A `refinement_violated`
  call now prints the solver's values (``for example, when `d` is `0` ``), labels where the
  failing value came from (the parameter or `let`, and the `if` condition the call sits
  behind), and words the guard over the call itself: `if d != 0 do safe_div(10, d) else …
  end`, with every parameter the precondition names read at the call (`i < len(items)`,
  not `_ < len(xs)`). A literal gets "`0` can never satisfy `b != 0`" instead of a generic
  note, and a pass-site error no longer prints the internal `(cb_x)`. When every argument
  is concrete and the callee needs no I/O, the call is run once in the interpreter, step
  limited, and a failure is reported in one line: ``running `safe_div(10, 0)` panics:
  division by zero``. A definite `return_refinement_violated` shows the run too (`but
  bad(-1) returns -1.`). None of this changes which programs are accepted.
- **A hot deploy checks an undecided migration on the live state before activating it.**
  A `--hot-reload` build carries, beside each `<actor>_migrate_state` whose actor has field
  refinements or an `@invariant`, a function that runs the migration and evaluates the new
  contract. Before `ACTIVATE`, the reload server runs it on a copy of every live actor's
  state. A failure refuses the deploy with the actor, its pid and the failing conjunct
  (`ERR migration_check Counter pid:0 @invariant: not_137(count)`), and nothing changes. So
  a migration accepted with `--accept-unproved` is still checked on the data it will meet.
  A converted message that fails the new handler's refinements is dropped, like a `None`.
  See docs/hot-code-reload.md, "Undecided migrations are checked on the live data".

- **Hot-reload migrations are checked on every build, with a counterexample.** When an
  obligation in an `<actor>_migrate_state` or `<actor>_migrate_msg` can't be proved, the
  compiler runs the migration on small old values. An input whose result the new actor
  rejects is now an error that names it: `but tally_migrate_msg(V1.Bump(0)) returns
  Some(Tally.Bump(0))`. Before, this was a "not verified" hint. When the project was
  hot-deployed before, the running version's state refinements
  (`.march/<name>_hot.so.schemas.json.prev`, or `--hcr-baseline <path>`) are assumed of
  `migrate_state`'s record parameter. A migration that is correct for the running version
  therefore proves, and an old message the running handler refused is never offered as a
  counterexample.
- **An actor's message can be qualified by its actor.** When two actors (or an actor and a
  variant) share a message name, `Counter.Tally(1)` (also `Counter_Msg.Tally(1)`, and
  `Outer.Counter.Tally(1)` for a nested actor) selects `Counter`'s message on both backends.
  A `migrate_msg` that keeps a message's name can now write `Some(Tally.Bump(n))`. The
  `ambiguous_constructor` and `send_wrong_actor` diagnostics suggest the qualified spelling
  instead of renaming a handler. A refined handler parameter is now checked at every
  construction of a shared message name, by its qualifier or its type.

- **More stdlib laws: `List.take_append`, `List.drop_append`, `List.nth_opt_append`, and
  result types on `Math.min_int`, `max_int` and `clamp_int`.** The three lemmas state what
  `take`, `drop` and `nth_opt` do on `append(xs, ys)` at `len(xs)` or an index inside `xs`;
  calling one proves what unfolding runs out of fuel on. `min_int(a, b)` now has the type
  `{Int | _ <= a && _ <= b && (_ == a || _ == b)}` (and dually `max_int`), and
  `clamp_int(x, low, high)` is within `[low, high]` when `low <= high`; the condition is in the
  result, so no existing call gains an obligation.

- **A refinement on a field of an anonymous-record parameter is now checked.** In
  `fn f(r : { v : {Int | _ > 0} })` the body may assume `r.v > 0`, and each caller must
  establish it. Before, the refinement was ignored on both sides. Likewise
  `fn f(r : {T | _.v > 0})` now gives its body the fact at a call's precondition, not only
  at its result.
- **A `--hot-reload` build rejects an `@invariant` the deploy gate can't read.** The error
  (`invariant_not_deploy_checkable`) points at the unsupported part. `--accept-unproved
  <Actor>.state` turns it into a warning and records the override in the patch. Before, the
  build printed a one-line warning and the actor could never be hot-deployed.
- **A hot deploy's `--accept-unproved` override is signed into the patch and audited.**
  forge builds the patch with it, the compiler writes the accepted laws into the actor's
  schema (`"accepted_unproved"`), and the reload server's audit line for the activation
  records them, so `audit.jsonl` shows which laws went out without a proof. forge refuses an
  override that a pre-built patch (`--so`) doesn't carry; rebuild it with
  `march --accept-unproved …`.
- **UDP in the standard library: `Udp`.** Datagram sockets built for packet rate. Every send
  and receive moves a batch per kernel crossing: on Linux `recvmmsg`/`sendmmsg` plus UDP GSO
  (up to 64 datagrams per transit) and opt-in GRO, elsewhere a nonblocking drain loop. On a
  Linux loopback that is about 2.9M datagrams/s at 64 bytes, and 3.4M/s at 1200 bytes with
  GRO. Waits park the task, not an OS thread. Sends wait for buffer space instead of
  dropping; `Udp.stats` reports the datagrams the kernel dropped. `open_sharded` spreads
  one port over several sockets (SO_REUSEPORT), and connected sockets report ICMP
  port-unreachable. IPv4 and IPv6. `bench/udp_flood.march` measures it. The module is
  `cap verified`: ports, batch sizes and shard counts are refined, so `Udp.open(h, 70000)` is
  a compile error, and the counts `send_batch` and `open_sharded` return are proved.

- **`--refine-infer` proposes lemma calls.** At a call the refinement checker could not finish
  because the proof needs more unfolding of a function, `march --check --refine-infer` and
  `forge refine --infer` look for a lemma, yours or the standard library's, whose theorem is
  about a call in the arguments. For `need_same(xs, List.reverse(List.reverse(xs)))` it proposes
  `List.reverse_reverse(xs)`. Every candidate is checked by checking the program again with the
  call in it, and `--refine-infer-apply` writes the call above the statement. When no lemma
  closes the call, it prints the lemma that would, for you to prove. `--refine-infer-kinds=lemma`
  selects this kind on its own; the JSON output gains `lemma_calls` and `lemma_none`.

- **Law coverage: which pure functions have laws, and how tightly.**
  `march --check --law-coverage FILE` lists a file's pure functions by whether a proved
  lemma's theorem calls them (unproved laws are shown apart, higher-order functions listed
  separately), and `--law-coverage-json` gives the same as JSON. `--law-strength` adds, for
  each covered function, the small edits to its body (return a parameter, swap arguments,
  change a literal or comparison, swap match arms, drop the recursive call) that every law
  covering it still accepts. `--law-coverage-all` reports every user file the check loaded,
  and `forge audit --laws [--strength]` runs it over a whole package at once.
- **`List` ships lemmas about its own functions.** `List.append_nil`, `append_assoc`,
  `len_append`, `reverse_append`, `reverse_reverse`, `len_reverse`, `len_take`, `len_drop`
  and `take_drop` can be called from any program to give the refinement checker that
  theorem as a fact, for example `len(append(a, b)) == len(a) + len(b)` after
  `List.len_append(a, b)`. They cost nothing at run time. They are proved once and recorded in
  `stdlib/lemmas.verified`, so a check does not prove them again. `List.filter` also gains a
  proved `len(_) <= len(xs)` contract.
- **Search laws by shape.** `forge search --law "f(f(x)) == x"` finds every lemma of that
  form, whatever its functions are called: a one-letter callee stands for any function and
  any other name for any term. `--law "f(x, Nil) == x"` finds right identities.

- **A refinement can say what each half of it means.** Write a message after a
  conjunct with `else`: `{Int | _ >= 0 else "index must not be negative" &&
  _ < len(xs) else "index must be less than the list's length"}`. A call that
  breaks a conjunct now leads with its message and names that conjunct alone
  (`argument `n` of `List.nth` does not satisfy precondition `_ >= 0``), and the hint for a
  call the checker cannot prove carries the message of the conjunct it could
  not establish. `else` binds tighter than `&&`; a conjunct without a message is
  reported as before. The stdlib's two-sided bounds carry messages: `List.nth`,
  `Array.get`/`set`, the `Simd` lane accessors, `DateTime.fixed_zone` and
  `fixed_zone_hm`, `Random.bernoulli`, and `Stats.percentile`/`quantile`.
- **z3 ships with the toolchain.** Every release archive includes z3 4.16.0 at
  `libexec/z3` (static on Linux), with its license in `licenses/`, so refinement types
  are checked on a fresh install with nothing else to install. March looks for z3 in
  `MARCH_Z3`, then next to the running `march` (through forge's `~/.march/current`
  symlink), then on `PATH`. The pinned version lives in `z3.version`.
- **A warning when refinements could not be checked.** A program with refinements of its
  own gets one `solver_unavailable` warning when no z3 can be used (none found,
  `MARCH_Z3` pointing nowhere, a z3 that fails `--version`, or one that crashes or stops
  answering mid-run), with how to fix it; the build still succeeds. Under `cap verified`
  the error now says the solver could not be run. Another z3 version is used with a
  `solver_version_mismatch` warning. Both have `march --explain` pages.
- **`--refine-rlimit N` and `[refine] rlimit = N` in `forge.toml`** raise the per-query
  solver limit for a project with a known-hard proof. forge passes the setting to every
  `march` it runs.
- **Interface laws.** An interface can declare laws, written as `@[lemma]` signatures
  with no body (`@[lemma] fn combine_assoc(x : a, y : a, z : a) : {Unit | ...}`). The
  checker checks each law for every `impl`, using that impl's methods (and the
  interface's defaults): a proved law is silent, a broken one is an error with a
  counterexample, and one it cannot prove is `lemma_unproved` and is tested by
  `forge test`. An impl can supply a proof as a `@[lemma]` with the law's name. Impls in
  other files and methods that take `Unit` are covered. `forge test` runs a proved law
  compiled too, through the real impl. Laws never run in your program.

- **Lemma rewrites in the editor.** When a proved `@[lemma]` states an equation
  `lhs == rhs`, the language server offers a code action that rewrites an expression of
  the shape `lhs` into `rhs`, named after the lemma ("Rewrite to `Cons(1, zs)` (by the
  proved lemma `cat_nil`)"). Unproved lemmas offer nothing. Lemmas of imported project
  files and of the stdlib (listed in `stdlib/lemmas.verified`) are offered too, with their
  module's functions qualified.

- **Refinement proofs take decided steps (fuel).** The checker now expands a
  reflected call that another call's definition produces when its branch is already
  decided (its argument is a constructor, or known to equal one), up to a per-function
  fuel, default 2. So `len(cat([1], [2])) == 2` and `rev(rev(xs)) == xs` (with its
  lemmas, no intermediate `assert`s) now prove. `@[reflect(fuel: N)]` sets the fuel
  from 1 to 8, and `@[reflect]` asserts a function is reflected: the new error
  `invalid_reflect` names why when it is not. Some calls that used to be skipped as
  `reflect-fuel` are now proved or, where the contract is really broken, reported as
  violations.
- **Refinement proofs see through `List.filter` and `List.map` with a lambda.** A call
  of a function that takes a function, given a lambda or a reflected function's name,
  now has a definition of its own: the function's body with the lambda put in. So
  `fn pos(xs) = List.filter(xs, fn x -> x > 0)` is reflected, and
  `need_eq([1], List.filter([1], fn x -> x > 0))` proves. A lambda may read the
  caller's variables. `--reflect-report` lists the function taking functions as
  `specialised`, and `--reflect-parity` checks each such call against the
  interpreter. A `let`-bound lambda, a function parameter or a function returned by a
  call is not used this way.

- **Lemmas: `@[lemma]` proofs for refinement types.** A lemma states a theorem in its
  result type, `{Unit | P}`, and proves it with ordinary code: `match` and `if` for
  cases, a recursive call as the induction hypothesis, calls of other lemmas, and
  `assert` for intermediate steps. A proved lemma's theorem becomes a fact after each
  call, so `cat_nil(xs)` lets the checker know `cat(xs, Nil) == xs`. A lemma that does
  not prove gives no facts and draws `lemma_unproved`. Lemmas never run: every lemma
  and lemma call is removed before the program is built or interpreted, whether or not
  it was proved, so a program behaves exactly as it would without them. New
  diagnostics: `invalid_lemma`, `lemma_unproved`, `lemma_unproved_call`,
  `lemma_argument_impure`. The editor re-checks a file when a lemma it uses changes or
  stops proving, and shows a lemma's theorem on hover.

- **`forge test` tests lemmas.** Each project file with an `@[lemma]` is checked with
  the new `march --check --lemma-test`, which evaluates every lemma's theorem on
  generated inputs (boundary Ints and 100 draws from a fixed, printed seed). An unproved
  lemma becomes a property test: a false theorem prints a concrete counterexample and
  fails the run, and a true one reports "tested, not proved: N inputs". A proved lemma is
  checked again in the interpreter and in a compiled program; if it is false in either,
  that is a compiler or runtime bug, and the run fails.

- **Laws in `forge doc` and `forge search`.** A function's API page lists, under
  "Laws", the lemmas whose theorem calls it, with the theorem as written (march_doc).
  `forge search --law TEXT` finds lemmas by the text of their theorem or by a function
  they mention, and a name search for a function also finds the lemmas about it.

- **Parallel combinators reject closures that capture a native handle.** A
  lambda passed to `List.pmap`, `List.pfilter`, `List.preduce`, the
  `Parallel.*` family or `Task.async_stream` may no longer capture a
  `resource` value from an `extern` library, directly or inside a record,
  variant, list or tuple, since nothing says the C library is safe to call
  from several threads. The check follows the lambda through your own
  functions that pass it on, and reports at the function, naming the
  variable and the combinator (`portable_capture`). Create the handle inside
  the lambda, or use the sequential version. `task_spawn` and `Task.async`
  are unaffected.
- **A must-reject corpus for the refinement checker.** `specs/lang/refine/reject/` holds 20
  programs, each with one obligation that must be reported violated (one per obligation
  kind, one per fixed false proof), and `specs/lang/refine/check_refine.sh` runs them in CI.
  Before it, a checker that proved everything passed every refinement gate. Three fixtures
  the checker wrongly accepts today are listed in `known-accepted.txt`, which may only
  shrink; one is new: a refined session payload type (`Client -> Server : {Int | _ > 0}`)
  is not checked at `Chan.send`.

### Changed

- **The raw capability builtins are stdlib-only.** A program can no longer call
  `print`, `print_line`, `print_stderr`, `io_read_line`, `file_read`, `file_write` and
  the other file and directory builtins, `dns_resolve`, the `process_*` operations,
  `unix_time`, `unix_time_ms`, `uuid_v4`, `uuid_v7`, `random_bytes`, the signal operations, `task_spawn`
  (and its `_link`, `_steal`, `_with_cancel` forms) or `vault_new` and the other Vault
  opens directly: a direct call skipped the capability check its stdlib entry point
  runs. The call is a `stdlib_internal` error naming what to call instead: `IO.write`,
  `IO.puts`, `IO.warn`, `IO.read_line`, `File.read`, `File.write`, `Dir.list`,
  `Dns.resolve`, `Process.env`, `Process.exit`, `System.now`, `System.now_ms`,
  `UUID.v4`, `UUID.v7`, `Crypto.random_bytes`, `Signal.watch`, `Task.async`, `Vault.new`, ... Each returns the
  operation's `Result(T, CapError)`. Where the entry point is a drop-in the error
  carries the rewritten call as a fix that `forge fix` applies: `file_read(p)` becomes
  `Authority.must(File.read(p))` (which panics if the operation is refused) and
  `print(s)` becomes `Authority.ignore(IO.write(s))`. A clock read like
  `unix_time_ms(())` becomes `Authority.must(System.now_ms())`, and
  `task_spawn(fn _ -> e)` becomes `Authority.must(Task.async(fn () -> e))`, and
  `random_bytes(n)` becomes `Authority.must(Crypto.random_bytes(n))`. `println` is
  unchanged: it already resolves to the stdlib's checked `println`.
- **New `Task.async_steal(pool, f)` and `Task.async_cancellable(f, token)`**, the checked
  forms of `task_spawn_steal` and `task_spawn_with_cancel`; like `Task.async` they take
  a zero-argument function.
- **`march caps`, the hot-reload manifest and the `--cap-sandbox` profile count a call of
  a capability operation's stdlib entry point** (`File.write`, `System.now_ms`,
  `Task.async`, ...) as they counted the raw builtin, so code moved off the raw builtins
  keeps its reported capabilities.
- **A literal path outside a scoped `needs IO.FileRead(...)` is now reported at the
  stdlib entry point** (`File.read("/etc/hosts")`, `File.open`, `Dir.list`,
  `Csv.read_all`, ...), not only at a direct call of the raw builtin.
- **`HttpServer.listen`, `spawn_n`, `bind_host` and `Udp.resolve` are checked capability
  operations, and return a `Result`.** `listen` and `spawn_n` check `IO.NetListen` on
  their port (and on a `plain_listener` port) before configuring or binding anything,
  `bind_host` checks it on the address, and `Udp.resolve` checks `IO.NetConnect` on its
  `host:port` (the target `Udp.open` checks) before looking it up. A refusal is a value, not a crash: `listen` and `bind_host`
  now return `Result((), CapError)`, `spawn_n` returns `Result(Int, CapError)`, and
  `Udp.resolve` returns the nested `Result(Result(UdpAddr, UdpError), CapError)`. Write
  `Authority.must(server |> HttpServer.listen())` to keep the old behaviour (a refusal
  panics with its reason). An existing `server |> HttpServer.listen()` (or
  `HttpServer.bind_host(...)`) written as a statement keeps compiling, and a refusal is
  then silent: the discarded `Err` is not reported, so wrap it in `Authority.must(...)`.
  The raw `http_server_listen` and `http_server_bind_host` builtins are now stdlib-only,
  like the other HTTP server opens.

- **A program that prints without any `needs` line is fixed by adding the `needs` line
  alone.** `main` with no `needs` clause and no `Cap` parameter is granted the module's
  `needs` line, so the missing-`needs` error's hint and `forge fix` no longer also give
  `main` a `Cap(...)` parameter. A `main` bounded by `needs ()` that performs IO is
  reported once, as `cap_grant`, with a fix that rewrites the clause to name what the
  program reaches (for example `needs IO.Console`), instead of a `cap_bound` error plus a
  `cap_grant` fix that added a `Cap` parameter and left the empty bound in place.
  That same request (`main`'s `needs` clause and `Cap` parameters, else the module's `needs`
  line; `needs ()` requests nothing) is what the program starts with at run time.
- **The test-only `MARCH_TEST_REFUSE` hook is removed.** Use `MARCH_GRANT` (or `--grant`)
  with a scope list that leaves the capability out.
- **One rule picks the program entry everywhere.** A bare `main` is the entry, else the last
  module-qualified `Mod.main`. Compiled code used to pick a later `Mod.main` over a bare
  `main`; it now agrees with the other runtimes.

- **Registering and finding actors by name needs the new `IO.Registry` capability;
  `forge fix` adds the line.** `Actor.register`, `Actor.unregister`, `Actor.whereis` and
  `Actor.registered` are charged `IO.Registry` (a child of `IO`, so `needs IO` still covers
  them). The missing-capability error carries `needs IO.Registry` as a machine fix.

- **The raw integer file, socket, TLS, UDP, WebSocket and process builtins are internal to
  the standard library; use `File`, `Socket`, `Udp`, `Tls`, `WebSocket`, `Process`.**
  Calling `tcp_send_all`, `file_read_line`, `process_wait_proc` and the rest of the
  Int-descriptor builtins from your own code is a `stdlib_internal` error that names the
  wrapper to use (`Socket.write(s, data)`, `File.read_line(h)`, `Process.wait_proc(p)`, ...).
  In exchange, using a handle you hold is no longer a capability operation: only the open
  (`File.open`, `Socket.connect`, `Socket.listen`, `Tls.client_ctx`, `Process.spawn_async`,
  ...) is checked, so a function bounded by `needs ()` may read, write, accept on or wait on
  a handle it was handed. `Socket.recv_exact(s, n)` is new, for reading an exact byte count.
  `IO.WebSocket` is now declaration-only.
- **The standard library's cluster plumbing over raw file descriptors is no longer callable
  from user code.** `NetKernel.send_frame` / `recv_frame` / `handshake*`, `NodeSend.cast*`,
  `NodeCall.call`, `NodeQueue.start`, `PeerReader.serve`, `ClusterConn.listen` /
  `accept_split*` / `connect_split*`, `ClusterNode.handshake`, `SessionNode.open` and the
  like are marked `@[stdlib_internal]`: naming one from your own code is a `stdlib_internal`
  error. Use `ClusterNode` and the typed node and session APIs instead.
- **A Float-valued `if` or `match` no longer allocates in compiled code.** Every
  `if c do a else b end` whose arms are Floats used to box its value on the heap and free it
  again at the join, a malloc and a free per evaluation; a nested `else if` chain paid once per
  level. The value now stays in a register, like an Int-valued `if`. A clamp-and-max loop went
  from 22 ns to 0.7 ns per element. Results do not change.
- **Compiled `NativeArray.get_*` / `set_*` no longer call into the runtime on the
  common path.** The bounds check and the load or store are emitted inline for every
  element width (int, float, f32, i32, u8); a `set` on an array with one owner writes in
  place inline. The runtime is called only for an out-of-bounds index (same message, same
  exit) or a shared array (same copy-on-write). Strata's fluid step got faster; see
  `specs/progress/2026-11-11-native-array-get-set-inline.md`.
- **Capability operations return `Result(T, CapError)`** (object-capability design,
  phase 1; breaking). Printing (`println`, `IO.puts/write/warn/read_line/read_byte/gets`),
  the clock (`System.now`, `System.now_ms`, new; `DateTime.now`, `local_now`), randomness
  (`Crypto.random_bytes/random_hex/hash_password`, `UUID.v4/v7`, `Random.int`, the
  ML-KEM/ML-DSA/NodeCert key and signing functions), the environment and the process
  (`Process.env/set_env/cwd/argv/pid/exit`, `System.*`, `Env.*`, `Config.from_env*`/`env`),
  spawning (`Task.async`, `async_stream`), opening a table by name (`Vault.new/open/whereis`,
  `ns_*`, `Config.new_store`), signals (`Signal.watch/raise`), files (`File.*`, `Dir.*`,
  `Csv.*`, `Seq.from_file_*`; the handle opens `File.open`, `File.open_write`, `File.with_open`
  and `File.with_open_write`, while the handle's own `read_line`/`write_to`/`seek`/`close` charge
  nothing), `Socket.connect*` and `Dns.resolve*` all return a `Result`
  whose `Err(CapError(...))` is a refusal naming the operation and the limit. Operations
  that already returned `Result(U, E)` now return `Result(Result(U, E), CapError)`:
  `Ok(Err(NotFound(p)))` is a missing file, `Err(CapError(...))` a refused one. A call used
  as a statement is unaffected; code that used the value gets the new diagnostic
  `cap_result_unhandled`, whose fix (`()` after a unit result, `Authority.ignore(...)`,
  `Authority.must(...)`) `forge fix` applies. `forge fix PATH... [--only CODE,...]` fixes
  files outside a project. The new `Authority` module (`check`, `describe`, `must`, `ignore`)
  and the Prelude types `CapError`/`CapLimit` carry it. The parallel `List` helpers compute
  sequentially when spawning is refused; `IO.inspect`, `debug` and the Logger never fail.
  What refuses is the run-time authority (phase 4, under Added); UDP, TLS contexts,
  `HttpClient` and `HttpServer` follow in phase 2. The REPL does not echo the `Ok(())` of a
  console operation. Reading stdin is now charged to `IO.Console`.
- **`forge fix` keeps a file's final newline**; it used to drop it from every file it fixed.
- **Capability checks run however a program is checked or run (object
  capabilities, phase 3).** The capability upper limit (each module's emitted code
  within its own `needs`) and host scopes on `IO.NetConnect` used to run in full only
  under `march --compile`. They now also run under `march --check`, `--check-json`,
  `--emit-core-ast`, `march check` (what `forge check` and `forge build` run), the
  interpreter, `--jit`, `march test`, the REPL (for a `mod` declared at the prompt;
  it now also holds that module's functions to their `needs` bounds) and the editor.
  A program those accepted can now be rejected the way `--compile` rejected it. A
  program the compiler cannot build (an interpreter-only builtin) runs with one
  `cap_unchecked` warning instead of a verdict. The interpreter caches a clean
  verdict, so only a changed program pays for the check (about 1.3 s for a small
  program); forge's check cache now also keys the compiler, so a compiler upgrade
  re-checks.
- **`Socket.connect` returns a `Socket`, not an `Int`; `Udp.UdpSocket`, `Tls.TlsConn`,
  `Tls.TlsCtx` and `WebSocket.WsSocket` can no longer be built from an integer.**
  Connections and listening sockets are reference-counted handles: `Socket.connect` /
  `connect_timeout` return `Result(Result(Socket, SocketError), CapError)` (phase 1's
  capability shape around the handle), every `Socket` function takes the
  handle, `Socket.close` returns `Result((), SocketError)`, and the new
  `Socket.listen(port)` / `accept` / `accept_timeout` / `local_port` / `close_listener`
  work on a `Listener`. A use after `close` is `Err(Closed)` (new in `SocketError`,
  `UdpError` and `TlsError`), and closing a socket another task is blocked on in `recv`,
  `accept`, `Udp.recv` or `Tls.read` wakes it with `Err(Closed)`, on macOS as well as
  Linux. `Tls.connect(s, ctx, host)` / `Tls.accept(s, ctx)` take the `Socket`; on success
  the `TlsConn` owns the connection (`Tls.close` closes both), on failure `s` stays the
  caller's. `opaque type` constructors no longer cross a module boundary (`Udp.UdpSocket(5)`
  is now `unknown_constructor`). Standard-library internals that still need the raw
  descriptor use `Socket.raw_fd` / `adopt` / `borrow`, marked `@[stdlib_internal]`: a user
  program naming one gets the `stdlib_internal` error.
- **Opening a listener, a UDP socket or a TLS context is a checked capability operation.**
  `Socket.listen(port)` returns `Result(Result(Listener, SocketError), CapError)` (checked
  as `IO.NetListen` on the port), `Udp.open` / `open_with` / `open_sharded` return
  `Result(Result(UdpSocket, UdpError), CapError)` (`IO.NetConnect` on `host:port`; one check
  covers every shard), and `Tls.client_ctx` / `server_ctx` return
  `Result(Result(TlsCtx, TlsError), CapError)` (`IO.NetConnect.TLS`). Wrap a call in
  `Authority.must(...)` to keep the old single `Result`. `HttpTransport`, `HttpClient` and
  `Tls.https_get` keep their single `Result` for now: a refused connect is
  `HttpTransport.Refused(reason)`, a refused TLS context `TlsContextError(reason)`.
- **The HTTP client and server use `Socket` handles, not descriptor numbers.**
  `HttpTransport.connect(req)` returns `Result(Socket, TransportError)` (same errors as
  before); `HttpTransport.request_on`, `stream_request_on`, `stream_chunked_body`,
  `stream_fixed_body` and `HttpClient.transport_keepalive` take the `Socket`, and a use
  after `Socket.close` is `Err(Closed)`. `HttpClient.run_on_fd` is renamed `run_on` (it
  had no callers outside the standard library). `HttpServer.Conn`'s first field is now
  the connection's `Socket`, borrowed from the server: closing it never closes the
  connection, and once the connection ends the socket is closed, so a `Conn` a handler
  kept reaches no descriptor. `HttpServer.fd` is `@[stdlib_internal]`. Handler unit
  tests build a request with the new `HttpServer.test_conn(method, path, headers, body)`
  instead of the 13-field `Conn(...)` constructor: replace
  `Conn(0, m, path, _, "", headers, body, 0, Nil, "", false, Nil, NoUpgrade)` with
  `HttpServer.test_conn(m, path, headers, body)` (a query string goes in `path` after a `?`).
- **`Channel.Socket` is now `Channel.ChannelSocket`** (and its constructor `Socket(...)` is
  `ChannelSocket(...)`). `Socket` is now a builtin type, the handle box of a network
  connection (ocap phase 2). A module's own type (variant, record or alias) named
  `Socket`, `Listener` or `Process` is still allowed and is always a type distinct from the builtin, never
  unified with it. Code that only goes through `Channel.new_socket` and
  the `Channel.socket_*` accessors is unaffected; code that names the type or matches
  on the constructor renames it.
- **`Process.spawn_async` returns a `Process` handle, not a `LiveProcess`.** Its type is
  `Result(Result(Process, ProcessError), CapError)`; the new
  `ProcessError = Closed | ProcessFailed(String)` carries the old `Err(msg)` as
  `ProcessFailed(msg)`. `Process.read_line(p)` returns `Result(Option(String), ProcessError)`,
  `write` and `kill` return `Result((), ProcessError)` and `wait_proc` returns
  `Result(Int, ProcessError)`; none of them needs a capability. `wait_proc` closes the handle,
  so every later use (a second `wait_proc`, or a `kill` that could reach a reused pid) is
  `Err(Closed)` (as is a `wait_proc` that races another one on the same handle). A `Process`
  dropped without `wait_proc` is released when its last reference goes (compiled) or when the
  garbage collector finalises it (interpreted): its pipes are closed, a child still running is
  sent SIGTERM and then SIGKILL, and a child that has not exited by then is reaped at the next
  spawn or release, so it is neither left running nor left a zombie.
  `Process.LiveProcess` is now opaque and internal to the standard library. Migrate by
  matching `Ok(Some(line))` where `read_line` returned `Some(line)`, `Ok(code)` for
  `wait_proc`'s code, and `ProcessFailed(msg)` for a spawn failure.

- **`float_to_int`, `float_truncate`, `float_floor`, `float_ceil` and `float_round` panic on
  NaN, the infinities and a result outside Int's range** (#1230), with
  `float_floor: value out of Int range` or `float_floor: cannot convert NaN to Int`, the same
  on the interpreter, compiled code and `--target js`. They used to return whatever the host
  gave: `float_floor(1e20)` was `-1` natively and `100000000000000000000` on JS, and
  `float_to_int(nan)` was `0` or `NaN`. `Math.floor`/`ceil`/`round`/`truncate` now return NaN,
  the infinities and values of magnitude 2^53 or more unchanged instead of a wrong Float, and
  `Json.to_string`, `DataFrame`'s JSON import and group-by hash, and `Plot` guard their
  conversions so they keep working on such values. The wasm runtime traps on them, and gains the
  missing `march_float_to_int`. See `specs/lang/type-system.md`, "Converting a Float to an Int".

- **Two variant types with the same short name in different modules are two types.** `A.Note`
  and `B.Note` used to be one type to the typechecker, so a value of one was accepted where the
  other was expected and the program then failed at run time. Passing one where the other is
  expected is now a type error (`expected `B.Note` but got `A.Note``); a program that mixed them
  needs fixing. Both may now `derive Json`, and each `from_json` decodes with its own type's codec.
  Two same-short-name record types that both derive Json are still rejected. A user type named
  like a built-in or stdlib type is still the same type as it (not yet fixed).
- **`HttpServer.idle_timeout` is enforced on both server modes,** and requests have
  deadlines. The event loop ignored `idle_timeout` and the thread pool used a fixed 10 s;
  both now close a keep-alive connection after the configured value (60 s by default). A
  request whose headers take longer than `header_timeout` (30 s from the first byte) is
  closed, and so is a body upload or a response write that makes no progress for
  `progress_timeout` (30 s); a slow transfer that keeps moving is never cut. An upgraded
  WebSocket is not subject to them.

- **`Math`, `Option` and `Result` are `cap verified`.** Every refinement contract and lemma in
  them is proved, and a test now fails if a change leaves one unproved (the same now holds for
  `Udp`, which already declared it). `List` is fully proved in ordinary programs but is not yet
  marked, because of a name clash when it is checked on its own.

- **Int `/` and `%` are faster in compiled code.** The zero-divisor check is now a test in
  the generated code instead of a call into the runtime, so LLVM sees the division: a literal
  divisor becomes a multiply, and a divisor the code has already tested is not tested again.
  `bench/int_divmod.march` runs in 0.31 s instead of 0.56 s, `bench/index_loop.march` in
  0.49 s instead of 0.64 s. A zero divisor still panics with `division by zero` /
  `modulo by zero`.
- **A module that calls C without `needs IO.Foreign` no longer compiles.** `extern_needs_foreign`
  was a warning, so a dependency could reach C while `forge audit` and `forge.caps.lock` showed
  nothing for it. It is now an error with the same `needs IO.Foreign` fix (and
  `IO.Foreign.Blocking` for a `blocking fn`; `needs IO.Foreign` covers both). A module that
  already declares it is unaffected. Declaring only the block's own capability (`needs Ffi`,
  `needs LibC`) does not count: add `needs IO.Foreign` beside it. `Js.Dom`, `Js.Audio` and
  `Js.Canvas` now do.

- **Breaking:** the generated `@[endpoints]` entry points over a cluster node no longer take
  the root capability. `<P>_Run.cluster_<R>`, `offer_<R>`, `initiate_<R>`, `offer_hosted_<R>`
  and `cluster_hosted_<R>` take the node first: `Echo_Run.initiate_Client(node, body)`, where
  it was `(io, node, body)`. A role with a grant line (`role Ledger needs IO.FileWrite`) takes
  one capability per granted path after the node, which the caller supplies:
  `Checkout_Run.offer_Ledger(node, fw, 64, body)`. A caller holding `Cap(IO)` writes
  `cap_narrow(io)` there. To migrate, delete the first argument of each call, and add the
  granted capabilities after the node for a role that has a grant. A program that plays its
  roles over a cluster node therefore no longer needs `Cap(IO)` at all, and a topology pool
  derives the capabilities its code uses: the `ingress` pool of `examples/lab_app` went from
  `IO` to six narrow capabilities, none of them network or root. `run_<R>` and `host_<R>`,
  which open their own connections, are unchanged. The `SessionNode` functions under these
  (`run_cluster`, `offer_role`, `initiate`, `offer_hosted`, `start_offered_role` and the
  hosted forms) lose their `io` parameter the same way, and `ClusterNode.with_session(node,
  ops, body)` is the new operation they use.

- `Gen.one_of` shrinks toward its earlier alternatives (list the simplest generator first).
  The generated values are unchanged; only a failing property's shrunk counterexample can
  differ.

- Diagnostics: a `main` that performs IO without declaring a capability is now reported even
  when the program has another error, listed after that error, so both can be fixed in one pass.
  It used to stay hidden until the other error was fixed, then appear as a new error. The error
  corpus's fix check now accepts a program whose fixes clear every error that has one, when the
  errors left are the ones that offer no fix.

- Diagnostics: three errors now say exactly what to write. `role_grant_exceeded` gives the widened
  `role R needs ...` line and the body's new parameter list (each granted capability is one more
  body parameter, so adding to the grant alone left the program rejected). `division_by_zero` on a
  divisor that is not a parameter (a pattern binder or a `let`) suggests an `if d == 0 do ... else
  ... end` guard, which the checker accepts, instead of a parameter annotation that cannot apply.
  A step stranded after a `choose` branch that ends in a `loop` or `stop` (`protocol_invalid`)
  names the branches it can move into and how a several-step branch is laid out. New
  `march --explain` pages for `role_grant_exceeded` and `division_by_zero`.
- A run-time failure in an interpreted program (`march FILE`) is now reported in the
  compile-error style: what happened, the source line with a caret, then each call that led
  there as a labelled excerpt, innermost first. It replaces the `panic: ...` line and the
  numbered stack trace, for panics, `todo`, failed assertions and run-time errors such as
  division by zero. `MARCH_BACKTRACE=full` still adds the standard library's calls. The exit
  code is unchanged.
- A compiled program that stops on an unhandled panic or run-time error now prints a report in
  the same style in place of the single `panic: ...` line: what happened, the `panic` / `todo` /
  `unreachable` call's source line with a caret, then the functions it was reached through,
  each shown by its first line. A compiled program does not record the line of each call, and
  the report says so. Source lines are read from the path given at compile time; when the file
  is not there the report gives `file:line`. `MARCH_BACKTRACE=full` adds the standard library's
  functions. The exit code is unchanged. Scripts that matched `panic: ` in a compiled program's
  stderr need the new wording (`The program panicked: ...`).
- Diagnostics, four messages that cost a second round of fixing:
  - A syntax error in a program whose `main` prints with no `needs IO.Console` now says so in a
    note. The compiler cannot check capabilities until the program parses, so that error used
    to appear only after the syntax was fixed.
  - A protocol state that is never used says what its role must do next and which function
    takes that step; closing the conversation at the top of a protocol's `loop` says a
    repeating branch comes back there and how to go round again.
  - `may crash D` naming a role that is not in the protocol lists the protocol's roles, and a
    crash branch on a role not declared `may crash` says to remove the branch.
  - The guard a refinement error suggests for a `List` call uses `List.length(xs)`; it used
    to print `len(xs)`, the refinement measure, which is not a function.
- A failed `assert` outside a test prints its own report (the line and both operands), then
  what it was reached through. Interpreted, it used to print that report inside a second
  report's headline.
- An unsupervised actor whose handler fails under the interpreter is now reported: the actor,
  the message it was handling with its arguments, the failing line, and its state at the time.
  The interpreter used to drop such a crash without printing anything.

- Diagnostics: more choreography role-body mistakes are reported in protocol terms. A payload
  of the wrong type names the step and points at its line in the protocol. A body calling another
  role's functions says "`Fan_A.send_Number` is a step of role `A`, but `st` belongs to role `B`"
  (`protocol_wrong_role`) and names the step `B` takes instead. An offer with a branch callback
  left out lists the protocol's branches and the missing ones, and when the conversation ends
  after that branch, offers a fix that adds a callback closing it. A step on a state already
  closed reports only the reuse, saying the conversation was closed. Two steps one role takes
  under the same label are reported once per role, without follow-on errors from the generated
  code. 24 more protocol and session error codes have a `march --explain` page.

- Diagnostics: a session-channel call at the wrong step of its protocol reads in plain terms:
  "`Chan.send` can't send here: at this point the channel must receive an `Int`", with the steps
  left on the channel and a label on the protocol it follows, instead of "channel is at
  `Recv(Int, End)` but I expected `Send(T, ...)`". `march --explain session_state_mismatch` has a
  page.

- Diagnostics: linearity errors say where the value went. The label "`h` was already consumed
  here" now adds "in the `Some(v)` arm" or "in the `else` branch", plus "every arm consumes it" when
  all of them do. For a closure body it adds "inside a closure that can run more than once (each
  iteration consumes it)". A linear value consumed only on paths that end in `panic` is reported as
  "never used on a path that returns". A label points at the arm or branch that returns without
  consuming it. A value passed straight into an expression that failed to typecheck (`clsoe(c)`,
  `c.foo`) no longer gets a linearity error on top of the type error.
- Diagnostics: a choreography role body that takes a step out of order is reported in protocol
  terms (`protocol_step_order`): "Role `Cons` tries to choose `more` or `done` here, but at this
  point protocol `Stream` says it must receive an `Int` from `Prod`", with a label on that
  protocol step and the generated function that takes it, instead of a mismatch between two
  generated state names (`S_choose_more_done`, `S_recv_Msg_Prod_Cons_1`).

- Diagnostics: a protocol step that can never run, because it comes after a `loop`, is underlined
  itself, with a label on the loop, instead of the whole `protocol`. A receive from a role that
  `may crash` without an `or crash do ... end` branch now comes with a fix that inserts one, telling
  each remaining role from the detecting role.

- **`forge deploy hot` refuses a migration law it can't prove, instead of letting it through.**
  An unproved or unchecked law (a predicate the schema can't record, an `@invariant` outside
  the supported grammar, a baseline from a compiler older than the contract check) refuses the
  deploy, unless it is named with `--accept-unproved <Actor>.state`, `<Actor>.<Handler>` or
  `<Actor>`. A counterexample always refuses. A missing compiler (`MARCH_BIN`) is now a
  refusal, not a silent skip. An unsupported `@invariant` is recorded instead of dropped.

- Diagnostics: a call whose argument has the wrong type no longer makes every later use of its
  result fail too. `List.append([1, 2], ["a"])` reports `"a"` once; its result is no longer taken
  to be a `List(Int)` that the next line then misuses. A result the function declares outright,
  like `parse : String -> Option(Int)`, is kept, so its own checks still run.

- Diagnostics: a type mismatch inside a constructor or a list, tuple or record literal now points
  at the part that is wrong (`[1, 2, "three"]` underlines `"three"`, `Ok(string_to_int(s))`
  underlines `string_to_int(s)`) and names the path to it ("In a list element of the `ports`
  field of …"), instead of underlining the whole literal with "Argument to constructor `Cons`".

- Diagnostics: a lambda whose result is wrong is blamed at its body, not at the call it is passed
  to. `List.map(xs, fn x -> x + 1)` where a `List(String)` is expected now underlines `x + 1`
  and says `List.map`'s `b` is this function's result; a record or tuple result narrows to its
  wrong field or component.

- Diagnostics: an `if` or `match do` whose type is known (a declared return type, an annotated
  `let`, a parameter) blames the branch that disagrees with it. `if n >= 0 do "positive" else -1
  end` in a function returning `Int` now underlines `"positive"` ("In the `if` branch.") instead
  of the whole `if`, followed by a second error blaming `-1` for not matching it. An `else if`
  chain reads as one `if`, and a `match do` arm that disagrees with the first arm is underlined
  itself, with the two types the right way round. An operand of a binary operator is named as
  one ("This is the left side of `++`, which joins two `String`s.", "This is the right side of
  `+`, and both sides of `+` must have the same type.") instead of "argument #1 of a function
  call", with the other operand as the origin, and is reported before a mismatch on the whole
  expression that starts at the same place.

- Diagnostics: a type mismatch deep inside two types now reports the whole pair, with a note
  that prints the provided type and puts a caret under each part that differs, instead of
  naming only the innermost pair. Passing a `Result(List(Int), String)` for a
  `Result(List(String), String)` used to say "expected `String` but got `Int`" and suggest
  `int_to_string`; it now says "expected `Result(List(String), String)` but got
  `Result(List(Int), String)`" and marks the `Int`. Long types hide the parts that match
  (`{ ports : List(Int), … }`).

- **Refinement verdicts no longer depend on machine load.** Each z3 query runs under a
  fixed resource limit (`rlimit`: 3,000,000 steps, about four times the costliest proof in the
  corpus and stdlib, and 50,000 for stage-2 reflection queries) instead of a 3-second wall-clock
  timeout, after a reset, so the same query gets the same answer on every machine and
  platform. A 60-second backstop only catches a z3 that has stopped responding.
- **Refinement caches are keyed by the z3 version, the limits and the platform.** A z3
  upgrade or a new limit never replays an old verdict; entries written before this change
  are not used. An `unknown` from the limit is now cached like any other answer; a query
  z3 rejects never is.
- **CI uses the pinned z3 on every platform** (built from source and cached) instead of
  the package manager's, and a new `refine-agreement` job requires every refinement
  verdict to be the same on darwin-arm64, linux-x86_64 and linux-aarch64.
- Diagnostics: a rendered diagnostic's header names its category instead of a bare `ERROR`:
  `-- TYPE MISMATCH ----`, `-- CAPABILITY ----`, `-- PROTOCOL ----`, and for a warning or hint
  `-- WARNING: UNUSED ----` / `-- HINT: REFINEMENT ----`. `--check-json` objects gain a
  `category` field (existing fields unchanged). Errors found while expanding `derive`,
  `satisfy`, `@[endpoints]` and `@[remote]`, and the compiled backend's "interpreter-only"
  rejections, are no longer raw `file:line:col: error:` lines: they render like every other
  diagnostic (source excerpt, caret, code) and appear in `--check-json`. Messages follow one house
  style (backticks, capitalised, full sentences), checked by the error corpus; e.g. a handler that
  returns the wrong type now says "The handler for `Poke` in actor `A` must return the actor's
  new state, a `{ n : Int }`, but returns `Int`."
- Diagnostics: "did you mean" suggestions for an unknown constructor, actor message, variable or
  record field are ranked by type. A candidate that fits what the position needs (the actor of
  the pid in `send`, the annotated type, the field type) is shown alone, ahead of a closer
  spelling that doesn't: `send(a, Pokee(1))` now suggests only `Poke`, "a message of actor
  `A`", not `Post` and `Pong` from the HTTP modules. Stdlib constructors are offered only when
  nothing in your own code is in range, compiler-generated names (session states such as
  `S_end`) are never offered, and a misspelled record field gets a suggestion.
- Diagnostics: when no name is a spelling of an unknown function, the functions in scope that
  take the call's arguments are listed: `List.fodl(xs, 0, fn (a, b) -> a + b)` offers
  `List.fold_left` and `List.fold_right` with their signatures. A call whose arguments fit in
  another order says so, with the reordered call as a fix (`List.map(fn x -> x * 2, xs)`).
  A mismatch between two plain types with no hand-written hint names an in-scope conversion
  (`Use bool_to_string(x)…`, or your own `celsius_to_fahrenheit`). A call that fails
  `List.head`'s or `List.nth`'s precondition suggests `head_opt` / `nth_opt` with the `match`
  it needs. Suggestions never change type inference.
- Diagnostics: follow-on errors are dropped when another error already explains them: the type
  mismatch after a callback-arity error, "unused variable `x`" next to a misspelled use of `x`,
  `cap_grant` while the program has other errors, `cap_ceiling` alongside the matching
  `cap_needs`, duplicate reports, and the type and constructor errors that follow from an invalid
  protocol. The editor (LSP) drops the same ones.
- Diagnostics: a capability grant error (`cap_grant_exceeded`) now points at the call that needs
  the capability and labels each call on the way from `main`, instead of naming the chain in prose.
- Diagnostics: capability errors say what is wrong in capability terms. Passing one capability
  where another is needed (`Cap(IO.Console)` to a `Cap(IO.FileRead)` parameter) is a new
  `cap_mismatch` error ("`read` needs file-read access, but `c` is the console capability"),
  not a type mismatch, with one line placing the two in the lattice and a fix: `cap_narrow(c)`
  when the capability contains the one needed, otherwise a new `main` parameter passed to the
  call. A missing `needs` names the code and what it does ("the `Inc` handler of actor `Counter`
  prints", "the body of role `Cons` writes a file") and points at that call. One missing
  authority is one error: the `needs` error, `main`'s missing or too-narrow grant and the
  capability mismatch for the same capability merge, and the merged fix carries every edit
  (`--check-json` fixes may now be `{"kind":"multi","edits":[…]}`; `forge fix` and the editor
  apply them). `cap_grant_exceeded` and `role_grant_exceeded` gain fixes that add the capability.
- Diagnostics: `missing_impl` points at the operator or call that needs the implementation (`a < b`,
  `same(x, y)`) instead of the enclosing function, labels a generic function's `when Eq(a)` bound,
  and, for a type declared in the file, offers `derive Eq for T` (also `Ord`, `Show`, `Hash`) as a
  machine fix.
- Diagnostics: actor errors name actors, not their state records or generated message types:
  `send_wrong_actor` says "this pid is an actor `B`" and lists `B`'s messages; a wrong message
  payload says it is a message of actor `A` and points at the handler's parameter; a misspelt field
  in `{ state with … }` says it is `A`'s state and suggests the field (with a fix); a handler that
  does not return the state is reported in plain words, pointing at what it returns. A constructor
  shared by an actor message and another type no longer suggests the uncallable `A_Msg.X` spelling.
- Diagnostics: the rest of the actor checks follow the same style. `send_wrong_actor` says where
  the pid was spawned ("this pid is an actor `B` (spawned on line 24)") and labels that `spawn`.
  A missing codec for an `@[remote]` handler's payload is reported once, at the handler's
  annotation (`on Bump(h : Hit)`), instead of twice with no excerpt. `remote_actor_unroutable`
  points at the actor's name and labels each handler with why a remote message cannot reach it.
  `pid_serialize` names and labels the field holding the pid. A second handler for one message
  labels the first. A misspelt actor in `spawn` or in a supervise block reads "I don't know an
  actor called `Countr`. Did you mean `Counter`?", and a misspelt `strategy` lists the three it
  can be.
- Diagnostics: a missing JSON codec for `Node.send` / `Node.enqueue` gives its advice ("Add
  `derive Json for Ping` next to its declaration.") as a note, like the `@[remote]` case. A
  `migrate_state` / `migrate_msg` that does IO names the actor it migrates ("`counter_migrate_state`
  migrates actor `Counter`'s state, and `migrate_state` must be IO-free, …") and moves its advice
  to a note. A `spawn` whose argument count does not match the actor's `init` labels the `init`.
- Diagnostics: `role_grant_exceeded` points at the use and labels the callback and each call on
  the way, like `cap_grant_exceeded`; in a `cap no_panic` module, a panic reached through several
  of its functions is reported once, at the panic, with a label on each caller.
- Diagnostics: `overlapping_impl` no longer prints a garbage position (`<none>:29:266475457`) for a
  generated implementation, and is dropped when `json_derive_name_collision` already explains it.

### Documentation

- **The home page and README say what March is for.** The home page now leads with what
  the compiler checks (authority, resource use, protocols, memory reuse) and adds a "What
  you can build" section. It no longer claims "Rust-like speed" or "no pauses": the wording
  is "no tracing garbage-collection pauses", and the tree-transform table shows March with
  reuse disabled beside the other languages. The hero's code tabs are now one short example
  per check (authority, actors, resources, protocols, failures, memory, contracts), some
  running programs and some ending in the compiler's own message. The README is shorter,
  opens with a capability-checked actor program, and links to the site for the language
  tour and tool reference.
- New page: "Upgrading to 0.7.0". It covers Int overflow panics and the wrapping functions,
  the `cap no_panic` overflow proof, pure `Show`/`Eq`/`Ord`/`Hash` impls, the one-time
  restart for hot reload, and the stricter `@[measure]` and termination checks.
- The Actors chapter no longer says `Actor.register` needs no capability: all four registry
  functions need `IO.Registry` (or `needs IO`). The 0.6.0 upgrade guide notes that an actor
  message can now be qualified by its actor.
- The home page REPL's example buttons are Actors, Pipes, Pattern matching, `let?`,
  Protocols, Comprehensions, Ping-pong (two actors), Safe HTML (`~H` escaping), CRDT (a
  replicated counter merging) and BigInt (50!). The old `let?` example never reached its
  error case (its "failing" input divided cleanly), and the std dev example printed its
  Floats as `(5, 2)`.
- The home page badge shows v0.7.0 (it still said v0.6.0). The docs index links four pages
  it had left out: Error Messages, Tetris Playground, From a Protocol to a Cluster, and What
  a Deploy Is Allowed to Do. Getting Started, the Language Tour and the "Coming from FP" page
  say "no tracing garbage collector", matching the home page.
- **Every cookbook "run" button runs.** 54 of the 151 March blocks on the cookbook and
  "Coming from" pages failed when run in the sidebar REPL: they used a value from an earlier
  block, had a placeholder body, used `1_000_000` (March has no digit separators), or need a
  file system, sockets or the DOM. Each now runs on its own, or, when it cannot run in a
  browser, shows only a copy button. CI runs every block.
- The Error Messages tour shows two more examples: a protocol step stranded after a `choose`
  branch that loops forever, and a division by a value from a pattern. The role-grant example
  explains its new help, and the error reference lists `protocol_invalid`,
  `protocol_same_participants`, `role_grant_exceeded` and `division_by_zero`.

- **The Type System chapter is restructured for first readers** ([Type System](docs/types.md)),
  like Pattern Matching, Interfaces and Capabilities: a plain opener, a which-type-do-I-need
  table, a how-it-fits table, a grouped index, everyday types before the advanced ones, and
  See also in place of Next Steps. It no longer says recursive functions need annotations;
  inference handles them.
- **Five more pages get the same first-reader layout:** [Module System](docs/modules.md),
  [Sigils & Templating](docs/sigils.md), [Foreign Function Interface](docs/ffi.md),
  [Stdlib Guide](docs/stdlib.md) and [Property Testing](docs/property-testing.md). Each
  has a plain opener, a which-form table, a how-it-fits table linking the related
  chapters, a grouped index with everyday sections first, Errors you'll see linking the
  Error Messages tour and `--explain` pages where they apply, and See also in place of
  Next Steps. Bodies are kept; the FFI page's first example now grants `main` the
  capabilities it uses, so it type-checks, and the Modules page no longer describes
  compiler internals or shows a stale error for a `ptype` constructor.
- **Removed pages.** The four 1.0 claim pages (`claim-deploys`, `claim-capabilities`,
  `claim-performance`, `claim-refinements`), the 0.3.0, 0.4.0 and 0.5.0 upgrade guides, and
  the Findings list on the [Multi-host Lab](docs/lab.md) page. Links to them are gone; the
  docs index links the 0.6.0 upgrade guide.
- **A scrolling explainer for distributed March**
  ([From a Protocol to a Cluster](docs/protocol-to-cluster.md)). It follows the lab app's
  16-line `Order` protocol a few lines at a time, then through the compiler (what the
  declaration rules out, and the five modules, 15 linear state types and 152 functions
  generated from it), into the Ledger actor, and onto a four-machine cluster that loses
  hosts and recovers. Each section has a pinned figure that changes as you scroll; the
  cluster and the actor are simulations, labelled as such. Every number, excerpt and
  compiler message on the page is generated by `scripts/gen-explainer-data.py` from the
  real compiler, and doc-lint fails if the lab app changes without a regeneration. A
  section on deploying to the running cluster is still to come.
- **A second scrolling explainer, on what a deploy is allowed to do**
  ([What a Deploy Is Allowed to Do](docs/deploy-authority.md)). It follows one dependency
  update to the lab app, a library that starts opening a socket, past each check that asks
  what code can reach: a module's `needs` lines, the grant on `main`, `forge deps` against
  the committed capability file, the capabilities the compiler derives for each pool of a
  topology, the generated firewall, `forge deploy hot`'s widening gate, and the node's own
  policy. The pinned figures are one square per module of the program, and an animated
  topology: roles placed on machines from the file, sessions flowing, a machine stopped,
  and a patch stopped at each gate. The topology is a simulation, labelled as one. Every
  count and tool message is generated by `scripts/gen-authority-data.py` from the real
  compiler and forge; the page says which one line it quotes from the reference instead.
- **A third scrolling explainer, on what one owner is worth**
  ([What One Owner Is Worth](docs/one-owner.md)). One 31-cell tree, transformed by
  ordinary functional code, followed four times through the question "is anyone else
  holding this?": reused in place with zero allocation when `inc_leaves(t)` is the last
  use; copied cell for cell when the old tree is read again, or kept in a Vault
  (`--why-copies` finds no copy there and the run copies anyway); its two halves
  rewritten on two tasks with no lock. Then the same question as a type: `linear` (exactly
  once) and `affine` (at most once), with the compiler's refusals for a second use and a
  forgotten value. Then the contract that keeps a function allocation-free: `@[no_alloc]`,
  its `transient` form, the boxed-aggregate case, the limit that a contract is about the
  function's own code and not its callers, and the designed, unshipped `@[alloc_bound(N)]`.
  The pinned figures are the heap (cells with their counts, a cursor walking them, a copy
  tree growing beside), a token moving through a linear function, and an allocation
  ledger. Every count comes from the runtime's own allocation trace and every message from
  the compiler, by `scripts/gen-ownership-data.py`.
- A new Error Messages tour (`/docs/error-messages/`): 34 real compiler errors, from syntax
  slips through types, capabilities, linearity, actors, session channels, protocols and
  refinements, each with what `march --check` prints today. An error playground on the page
  comes loaded with 26 of them: edit one and check it again in the browser. The live compiler
  bundle gains `marchCheck`, which prints a program's diagnostics as `march --check` does,
  without the refinement checks (they need z3).
- The language chapters now point at the Error Messages tour. Types, Capabilities, Linear Types,
  Actors, Session Types, Choreography and Refinement Types each end with an "Errors you'll see"
  list linking to the tour examples for that area, and each `/docs/errors/<code>/` page that
  has an example on the tour links to it under "See it in the error tour". Every tour example
  has its own anchor (`/docs/error-messages/#counterexample`).
- The Refinement Types chapter (`/docs/refinement-types/`) drops its dated "What's new" box. Its
  "When to use refinements" table now points at refinement messages, reflection, lemmas,
  relational element refinements, abstract refinements, fold invariants, termination (`cap total`)
  and `--refine-infer`, and "On this page" lists those sections too.
- A new Lemmas guide (`specs/lang/lemmas.md`, `/docs/lemmas/` on the site): writing `@[lemma]` proofs by induction,
  `assert` steps and fuel, using lemmas with refinements, and what `forge test`, `forge doc`,
  `forge search --law` and the editor do with them.
- `march --explain` pages for `cap_grant_exceeded`, `cap_ceiling`, `cap_widen`, `cap_deserialize`,
  `proof_cap_return`, `proof_cap_mint_private`, `io_not_allowed`, `send_wrong_actor`,
  `actor_handler_state_type` and `codec_missing`.
- `march --explain` pages for `spawn_not_actor` and `supervise_field_missing`.

- **Native compiles are about 45% faster for small programs.** Code the program
  cannot reach (most of the prepended stdlib) is now dropped right after
  defunctionalization instead of after the optimizer, so Perceus, drop, escape
  and the optimizer no longer run over ~9,000 unused functions. Programs are
  the same apart from some inlining choices, which now count only reachable
  callers. `--disable-pass dce-early` turns it off.
- **`--hot-reload` builds are about twice as fast.** A hot-reload server build
  now links the precompiled C runtime (only the four files that read its
  signing key and HCR identity are compiled per build), builds its HCR
  manifest once instead of twice, reuses typecheck's role-capability solve,
  and the refcount-inlining rewrite no longer allocates per character. The
  emitted program is unchanged.

### Fixed

- Programs with unscoped capability requests can call statically linked
  host functions in freestanding WebAssembly without an environment-grant runtime.
- **Wasm32 preserves the sign of tagged integers.** Negative integers that fit in a
  tagged pointer keep their sign when read from erased storage or passed through a closure.
- Compiled string interpolation now links against the freestanding WebAssembly
  runtime when it combines three or more parts.

- Compiled calls now use the module alias in their own scope when a library
  and its caller reuse the same alias name for different modules.

- **Large string joins use linear memory in freestanding WebAssembly.** String joins
  now allocate a single result buffer, avoiding an out-of-memory trap from retaining
  copies of every intermediate prefix when serializing arrays.
- **An overflow panic inside a local function names that function's own file and line.** A
  local function (`fn go(...)` inside another function) was reported at the declaration of
  whichever local function of the same name the compiler had processed last, so an Int
  overflow in the standard library's `length` printed a line of `stdlib/shell_render.march`.
  The same wrong location was in the function table that crash backtraces and
  `--debug-info` read. Each local function now reports its own declaration, and a
  top-level standard-library function such as `reverse` or `map`, which could lose its
  location to a module function of the same name, keeps it.
- **Roles, topologies and `restrict` handle the actor kinds** (object capabilities, phase
  7). `role R needs Actor.Introspect` (or `Actor.Debug`) is now accepted, and a role whose
  code reaches `Actor.introspect()`, `Actor.pid_from_int` or `Actor.debug()` without that
  grant is a compile-time `role_grant_exceeded` error instead of passing the check and being
  refused only at run time. A topology app's generated `main` requests the actor kinds its
  roles are granted, and a pool's written caps bound them. `restrict Actor.Introspect do ...
  end` (and `Actor.Debug`) now works; it was rejected as an unknown constructor.
- **An HTTP connection that reuses a closed connection's descriptor number works.** When
  closing a connection timed out waiting for a task still using its socket, the next
  connection given the same descriptor number had every wait on its socket fail until it
  closed. The stale cancellation is now dropped when the number is reused.
- **Recursion through scoped functions no longer overflows the stack.** A function whose
  whole body is a `restrict` block, calling itself, and two functions with scoped `needs`
  clauses that tail-call each other, used one stack frame per call in a compiled program,
  and 100,000 calls died with SIGBUS. Both now loop like an unscoped tail call, with the
  same authority in force.
- **Two modules that each declare a type of the same name, with a constructor of the same
  name but different fields, now compile correctly.** Compiled code laid both out as one of
  them, so the other module's field was stored at the wrong type (`Safe(Int)` beside
  `Safe(Float)` failed in clang; `Safe(Int)` beside the standard library's `Html.Safe`
  could pick either layout depending on program size). Each module's own code now uses its
  own layout.
- **`march --jit` reports an interpreter-only builtin as an error in your program.** A
  program calling one (such as `App.stop`) is refused by `--compile` with a diagnostic at
  the call; `--jit` printed "internal compiler error", a backtrace and a request to file a
  compiler bug, and exited 3. It now prints the same diagnostic and exits 1.
- **A call into a lazily loaded standard-library module is type-checked.** Its functions
  were bound with no type, so any argument was accepted; an ill-typed call could crash the
  REPL and an `Int` result printed as a wrong number. Only the internal `LazyNicheProbe`
  module is loaded this way today.
- **`Logger.with_scope(fields, fn -> ...)` runs in the interpreter.** A thunk written with
  no parameter matched the declared type and ran compiled, but the interpreter stopped
  with "arity mismatch: expected 0 args, got 1". `Logger.with_span` and a direct
  `try_finally` with `fn -> ...` callbacks had the same failure. Both `fn -> ...` and
  `fn _ -> ...` now work on both.
- **`Hamt` no longer loses a key, or hangs, when two hashes agree on their low 35 bits.**
  With a hash function that returns more than 35 bits (the builtin `hash` returns 62),
  the second of two such keys could not be found or removed, and inserting it again never
  returned (a stack overflow when compiled). Such keys are now kept side by side like any
  other hash collision. `Map` and `DataFrame` masked their hashes already and were not
  affected.
- **On Linux, a TLS write to a peer that has gone no longer kills the process.**
  `Tls.write` (and a `Tls.read` or `Tls.close` that had to send) on a connection the peer
  had reset raised SIGPIPE, and the program exited with status 141. It now returns
  `Err(TlsError)`. macOS was not affected.
- **`File.close` reports a write that fails when the file is flushed.** Writes through a
  `File.Handle` are buffered, so a full disk or a quota often shows up only when the
  handle is closed. `File.close` returned `Ok(())` anyway and the data was lost silently.
  It now returns `Err(IoError(msg))` (the handle is still closed), and
  `File.with_open_write` returns `Ok(Err(IoError(msg)))`.
- **Closing a socket, listener or file after a caught panic inside an operation on it now
  releases it.** A panic between the start and end of one use (caught by `try_finally`,
  `Result.try_call`, a supervisor or a test runner) left the handle counted as in use for
  ever, so a later close did not release the descriptor: a `Listener` kept its port bound
  until the value was dropped. Compiled and JIT; the interpreter was unaffected.
- **A caught panic no longer leaks the authority of the functions it unwound.** A panic
  caught (`try_finally`, `Result.try_call`, a supervised actor's crash, a failing test)
  after passing through functions with a `needs` clause or `restrict` blocks left one
  authority record per such function allocated for the life of the program; a long-running
  server that catches panics under scoped functions grew by it. Compiled and JIT; the
  interpreter and the JS target were unaffected.
- **`Udp.recv` and `Udp.recv_batch` no longer drop a datagram when the socket is closed
  right after it arrives.** A receive that was waiting when another task closed the socket
  answered `Err(Closed)` even if a datagram had already reached the socket, and the
  datagram was discarded. It now returns the datagrams; only a receive with nothing to
  return answers `Err(Closed)`.
- **`Csv.each_row` and `Csv.each_row_with_header` close their file when the callback
  panics.** A caller that caught the panic lost one open file per failed call, and after
  enough of them every open failed with "Too many open files".
- **The native REPL keeps its authority after a panic inside a function with `needs`.** A
  panic raised in such a function left that function's `needs` in force for every later
  input, so an operation the session was allowed was refused "by function f's needs". The
  interpreter REPL was unaffected.
- **`march repl FILE` loads the library modules the file uses.** A preloaded file (as
  `forge interactive` and the REPL's `:load` give it) now finds the modules it names on
  `MARCH_LIB_PATH`, as a batch build does; they were "Unknown module". Its modules also load
  in dependency order (a library module checked before one it calls no longer fails), and an
  `impl` declared inside a module is visible to the rest of the file and to later inputs (a
  `show` of that module's type was "does not implement interface `Show`").
- **A library module's `let` that names one of its own functions compiles.** `let own =
  helper` at the top of a module loaded from `MARCH_LIB_PATH` (or of a nested module, naming a
  parent's function) referred to an undefined `@helper` when compiled; the interpreter was
  right.
- **Awaiting a task whose cancel token was already cancelled no longer hangs, compiled.**
  `Task.async_cancellable(f, tok)` with `tok` cancelled before the task first ran (before the
  spawn, or between the spawn and the task starting) skipped `f` without ever completing the
  task, so a compiled `task_await` on it waited forever and the closure leaked. The task now
  completes as cancelled and releases its closure and captures unapplied. The compiled answer
  for any cancelled task (`task_await`, `task_poll`) is now `Err("cancelled")`, the text the
  interpreter and `stdlib/task.march` already used, instead of `Err("task cancelled")`.
- **A compiled `Csv` open failure is `Err(FileError("<path>: <reason>"))`, as documented.**
  When the file could not be opened, `Csv.read_all`, `read_csv`, `each_row` and
  `each_row_with_header` returned the bare reason in a compiled binary (`Ok(Err(No such file or
  directory))`), so a `Csv.FileError(m)` arm never matched; the interpreter was right. The
  compiled error is now the same `FileError` value, path included.
- **A function named like a stdlib loop no longer leaks its capabilities into the stdlib.**
  A local `fn go(...)` (or any local `fn`) was not in scope for the rest of its block in the
  compiler's capability bookkeeping, so the stdlib's local `fn go` loops were recorded as calls
  of the program's own top-level `go`. A program whose `go` read a file had `println` and every
  function reaching such a loop charged with `IO.FileRead`: a function `needs` bound or a
  `restrict` block that only prints was refused, and `march caps` over-reported. Local `fn`s
  are now scoped like `let`s.
- **Diagnostics and refusals from a file loaded into the REPL name the file.** `march repl
  FILE`, the TUI and `:reload` lexed the file without its name, so a capability refusal read
  `refused by ... at .:18` and other errors and stack traces for its declarations named no
  file. They now name it, as the batch compiler does.
- **A compiled cancel token no longer reads as cancelled before it is cancelled.** Using a
  `task_cancel_token_new()` token more than once (`task_is_cancelled(t)` and then
  `task_cancel(t)`) made compiled code answer `true` to the first query, and a task spawned
  with `task_spawn_with_cancel` on a fresh token was skipped as if cancelled, so its
  `task_await` never returned. The interpreter was right. Tokens are now released correctly
  as well: each `task_cancel`, `task_is_cancelled` and `task_spawn_with_cancel` call used to
  leak a reference to its token.
- **A type of your own named `List`, `Option` or `Result` no longer hides the builtin one.**
  A top-level `type List` with `derive Eq` was rejected ("`List` expects 0 type argument(s)
  but got 1", in code generated for the file); a `type Result` inside a nested module made
  `Result(Int, String)` in the enclosing module an error; and in the interpreter a top-level
  `type Option` with `derive Show` ran its own `show` on the builtin `Some(1)`, which panicked.
  The user type is now its own type in all three places, and the builtin keeps its arity,
  constructors and `Show`/`Eq` impls beside it.
- **A hot deploy that changes an actor's state with no migration is refused under every
  `@compat` policy.** `@compat(forward)` (added fields) and `@compat(any)` used to let such a
  deploy through with no migration, so each running actor kept its old state record while the
  new handlers read the new layout, and the actor crashed on its next message (reproduced: a
  SIGSEGV reading an added field past the end of the record). `forge deploy hot` and
  `forge deploy plan` now refuse it and say why nothing was derived, and the reload server
  refuses it from any client (`ERR migrate_missing`). Most such changes still need no
  hand-written code: added fields with constant `init` values, a `migrate` clause and `--drop`
  derive the migration. `@compat(forward)` and `@compat(any)` remain valid spellings, but no
  longer waive a migration.
- **Three compiled-code memory bugs in dropping records and closures.** A record
  field that is a single-constructor wrapper around a heap value
  (`type Bag = Bag(Map(String, Int))`) could be released twice when the record was
  the last holder, crashing the program. A named record with a field that is another
  module's record sharing its short name with other types (`SwimDriver.State`) freed
  that field without releasing what it owned, a leak. A call to a function that
  returns a closure, with a record argument released after the call, crashed on the
  first use of the closure.
- **The editor no longer reports a false `@[no_alloc]` error on a call into another module of
  the project.** A `@[no_alloc]` function calling a function from a sibling file in the same
  forge project was flagged "calls through an unknown closure … I can't see what `Other.g`
  does" by the language server, while `forge build` accepted it. The server's contract check
  now lowers the open file together with its resolved imports and the stdlib, as the build
  does, and re-checks when an imported file changes.

- **A function value made at the interpreter REPL's prompt keeps the prompt's authority.**
  `let f = fn p -> File.read(p)` typed at the prompt was treated as module-level code and ran
  under whatever authority later called it.
- **A polymorphic function declared at the JIT REPL's prompt no longer crashes on its first
  call.** It now fails cleanly with ``jit error: no compiled body for `f` `` (the JIT never
  instantiates it; `specs/todos/2026-11-11-repl-nested-fn-decl-jit-error-hd.md`).

- **A function named like a builtin no longer captures the standard library's calls to that
  builtin.** An entry-module `fn not` (or any other builtin name, such as `negate` or
  `int_xor`) is the program's own function only in the file that defines it. Compiled natively
  and under `--target js`, the standard library's own calls to the builtin ran the user's
  function instead: `Topology.labels_of`, `VectorClock.compare` and others returned wrong
  results, and on `--target js` the capability policy ran it at every launch. The interpreter
  was already right.

- **Several `march repl` bugs fixed:**
  - `==` on a stdlib type (`Some(1) == Some(1)`, `[1] == [1]`, `Ok(1) == Ok(1)`) works again
    in both REPLs. It was rejected with "does not implement interface `Eq`".
  - The native REPL no longer gives a different answer the second time a session compares
    values of the same type. `Vault.get(c, "h") == Some(1)` was `true` once, then `false`.
  - Strings with non-ASCII text print as text: `"café"`, not `"caf\195\169"`. This applies
    to the interpreter REPL too.
  - A unit result prints `()`, not `1`.
  - A panic is reported as `runtime error: panic: ...` and the session goes on. It used to
    end the native REPL.
- **`Crypto.verify_password` no longer crashes on a stored hash with an iteration count of
  zero or below.** A compiled program panicked ("no pattern of this match matched") where the
  interpreter returned `false`; both now return `false`, so one bad row in a password table
  cannot crash the login path. The `pbkdf2_sha256` builtin now returns the same
  `Err("pbkdf2_sha256: invalid parameters")` on both backends for an iteration count of zero or
  below, or an output length outside 1 to 1024 bytes; the interpreter used to run one iteration
  and return `Ok`.
- **A function calling a helper defined below a `type` declaration got the wrong type.**
  The type checker orders a module's functions callee-first, but a `type` declaration
  between a caller and its helper ended that ordering, and the caller's result type was left
  free. `let s : String = count(xs)` was accepted when `count` returns an `Int`. In the stdlib
  this hit `Presence.entry_count`: the REPL printed its result as the tagged word (`5` for 2),
  and reading a `let` of it crashed the REPL.
- **Payload atoms (`:ok(7)`) work compiled.** Matching one that arrived through a function
  parameter (`fn describe(t) do match t do :ok(n) -> n ... end end`) was an internal compiler
  error. `to_string(:ok(7))` printed `:<atom>` and `:ok(7) == :ok(7)` was `false`. All three now
  agree with the interpreter. The match also works with `--target js`, where it had matched
  nothing. Payload atoms are freed when their last use ends; `Atom` is now reference counted like
  `String`. A nullary atom's compiled value changes (bit 0 is now always set).

- **`Map.int_cmp` and `Map.str_cmp` work as values in `march repl`.** `Map.get(m, 1, Map.int_cmp)`
  killed the REPL (bus error or SIGSEGV) whenever the key was present. A curried stdlib function
  passed as a value was called with the wrong number of arguments. Interpreted and compiled code
  were already correct.

- **A zero-argument lambda bound with `let` in `march repl` returns its value.** `let f = fn -> 1`
  then `f()` printed `= 0`, and `fn () -> "hi"` printed `= 1`.

- **A user type named `Result` or `Option` works compiled.** `type Result = Won(Int) | Lost` with
  `derive Show` failed to compile ("ambiguous interface-method call to `show`"), and declaring a
  `type Option(a)` in a nested module made matching the builtin `Option` that `string_to_int`
  returns crash with SIGSEGV. The user type now stays separate from the builtin of the same name.

- **A generic function whose type variable is only in its return type no longer crashes
  compiled.** `fn make_none() : Option(a) do None end` used as an `Option(Float)`,
  `Option(())` or `Option(Option(Int))` died with SIGSEGV at address 0x8: it was compiled once,
  generic, while the caller expected a different layout. Such a function is now specialised
  for each return type it is used at.

- **`on`, `loop`, `by` and `opaque` work as ordinary names.** They stay keywords only where
  written as one (`on Msg(…)`, a protocol `loop do`, `choose by` / `assert P by hint`,
  `opaque type` / `@[opaque]`); elsewhere a parameter `on`, a `pfn loop(…)`, a pattern variable
  `by` or a `let opaque = …` used to be a bare "I got stuck here". Float literals also take an
  exponent now (`1.0e-12`, `2.5E3`), which was a confusing "expecting `do`" error.

- **`compare` and `hash` can be passed as values in compiled code.** `OrderedMap.from_list(xs,
  compare)` (the form every `OrderedMap` example uses) and `List.map(xs, hash)` ran interpreted
  but failed to compile natively (clang: "use of undefined value '@compare'") and threw
  `ReferenceError` under `--target js`. An interface method used as a value now resolves to the
  implementation for its argument type, as a call does.

- **A discarded `Ok(())` is released.** Compiled code leaked the `Result` cell a call such as
  `println` returns in two places: a `match` or `if` used as a statement whose arms all end in a
  call, and a block-final `let _ = e`, which returned `e`'s value although the block's type is
  `()`. Both leak tools (`--rc-trace` with `scripts/gc-trace-report.py`, and LSan) reported one
  or two such cells on most programs, hiding real leaks.
- **`abs(-0.0)` is `+0.0` on the WASM target.** The WASM runtime computed `float_abs` as
  `f < 0 ? -f : f`, which kept the sign of `-0.0` (so `1.0 /. Math.abs(-0.0)` was `-inf`
  there and `+inf` everywhere else); it now uses the IEEE absolute value like every other
  backend.
- **A lemma can unfold a function whose parameter has a field refinement**
  (`fn mig(old : {Old | _.count >= 0})`). Before, such a function had no unfolding at all, so
  the rollback round trip of any actor with a refined state field was `not proved`.

- **Compiled HTTP clients read the response status, headers and errors correctly.** In
  compiled code every odd status code came back halved (201 as 100, 401 as 200, 503 as
  251), so `HttpClient.step_raise_on_error` let a 401 or 403 through as a success; every
  response had an empty header list, so `Http.get_header` found nothing and no redirect was
  followed; and a server that closed the connection without answering produced a 200 with
  an empty body. `HttpTransport` and `HttpClient` now give the same status, headers and
  `Err` as the interpreter.
- **A list (or other value) captured by a `task_spawn` closure and still read by the spawning
  thread no longer crashes compiled code** (#1266). A consuming `match` on a shared cell
  released the cell before taking its own references to the fields it pulled out, so
  another thread could free those fields in between; the compiled program died with
  SIGSEGV, SIGBUS or SIGABRT. The fields are now retained first.

- **`Process.kill` can no longer signal a recycled pid.** A kill racing a `wait_proc` on
  another task could reach a pid the wait had already reaped; it now signals only while
  the process's slot is live and not being waited on.
- **Matching `Process.ProcessError` from outside the module no longer warns of a missing
  case.** It is a plain `type`, like `Socket.SocketError`, so `Process.Closed` and
  `Process.ProcessFailed(_)` are seen as exhaustive.
- **A task still using an HTTP `Conn`'s socket (or a plain ws:// socket) when the connection
  ends can no longer read the next client's bytes.** The server closed the descriptor while
  such a use was in flight, so the number could be reused by the next connection under it.
  The connection's end now wakes the use and waits (up to 2 s) for it to finish before the
  descriptor is closed.
- **`Tls.https_get` checks the host it dials.** It connected with a raw dial that only the
  TLS-context permission covered; it now dials through `Socket.connect`, so `IO.NetConnect`
  on `host:port` is checked like every other connect. A refusal comes back as
  `TlsHandshakeFailed("connect: ...")` and nothing is dialled.
- **A dependency can no longer write to a socket it does not hold by forging a cluster
  record.** `PeerRegistry.Peer` held its connection descriptors as plain `Int` fields, and
  public functions write to them (`SwimDriver.dispatch`, `DistLink.resend_pending`,
  `Node.send`), so a module with only `needs IO.Mut` could build a `Peer` around a guessed
  descriptor number and send bytes into a connection the program held. The same was
  possible by spawning the cluster's `NodeQueue.Writer` actor and sending it
  `Configure(fd, ..)`, by putting a forged `SessionNode.Link` in a `Party` and calling
  `SessionNode.finish`/`serve`, or through the `fd_for` callback of `WorkDispatch.dispatch`.
  The descriptors of a `Peer` and a `SessionNode.Link` are now an opaque `PeerRegistry.Fd`
  only the standard library can make, `WorkDispatch.dispatch`/`dispatch_affine` are
  internal, and an actor marked `@[stdlib_internal]` (`NodeQueue.Writer`,
  `ClusterNode.CtlWriter`, `ClusterNode.ClusterNodeActor`) can be neither spawned nor sent
  a message from user code ("`NodeQueue.Configure` belongs to the actor `NodeQueue.Writer`,
  which is internal to the standard library", `stdlib_internal`).
- **A capability reached inside a standard-library closure is charged to the code that
  called the standard library, not to the program's entry module.** `march check` and the
  REPL rejected correct programs that called `Socket.write`, `Tls.read` or
  `HttpTransport.simple_get` (``Module `LibCheck` uses `IO.NetConnect` ``), and the other
  modes charged the capability to the entry module, so a nested module that called such a
  function without the `needs` line was accepted whenever the entry module declared it. It
  is now rejected there, as for a direct call.
- **Closing a TLS connection whose peer had already reset it no longer kills the process.**
  `Tls.close` sends close_notify; to a reset peer that write raised SIGPIPE, so a TLS server
  that closed after its client hung up could exit with status 141. The descriptor now gets
  `SO_NOSIGPIPE` at the handshake (macOS/BSD), and on Linux the close blocks and consumes
  the signal.
- **Awaiting a task twice is safe for any result type in compiled code.** A task whose
  result is a heap value (a `String`, a list, a record) handed its only reference to the
  first `task_await`, so a second `task_await` on the same task, or one after
  `let _ = task_await(t)`, read freed memory and could crash. The task now keeps its
  result until its last handle is dropped and each await takes its own reference.
- **A closure called from several threads at once no longer frees what it captured while
  another call is still reading it.** `Parallel.pmap` (and any closure shared between tasks)
  could crash compiled programs intermittently with SIGSEGV: one call released the closure's
  environment before it finished reading a captured value, so a concurrent call could free
  the value under it. Each call now keeps the environment until its last read.
  `test/native/native_arr_pmap_capture.march` crashed in about a third of its runs.

- **A user type named like a built-in or stdlib type is its own type.** `type CancelToken =
  Tok(Int)` used to be the built-in `CancelToken`, a user `Level` was `Logger`'s `Level`, and a
  program's own `Option` was the prelude's: a value of one type-checked where the other was
  expected, then took the wrong `match` arm interpreted or failed to compile (`clang failed`).
  The two are now distinct, and mixing them is a type error
  (``expected `CancelToken` but got `Main.CancelToken` ``). A program that declares such a type
  and uses only its own declaration is unaffected, and messages still print the short name
  unless the two types meet. Not covered yet: types declared at the REPL.
- **A compiled `match` arm with a qualified constructor pattern no longer returns the wrong
  constructor when it returns the matched value.** `match s do Shapes.Square(n) -> if n > 3 do s
  else d end ... end` returned the type's first constructor (`Circle(11)` for `Square(5)`) in a
  compiled program, with no error; the interpreter was right. It affected every qualified
  pattern form (`Mod.Ctor`, `Type.Ctor`, an actor's `Counter.Bump`) whose arm returns the value
  being matched. A bare pattern was not affected.
- **A derived `Show`, `Ord` or `Hash` no longer calls a user fn named like the method.** With
  `derive Show for P` and your own `fn show(_x : Int)` in the same module, `println(P(1, "a"))`
  printed `P(U, U)`: the generated code called `show(field)` and got your fn, on both backends.
  It now calls `Show.show`, `Ord.compare` and `Hash.hash`. Those qualified names also work
  where they did not before: `Ord.compare(1, 2)` on a primitive failed to compile ("no `Ord`
  implementation for type `Int`"), and under the interpreter `Hash.hash(x)` ran the wrong impl
  when two types implemented `Hash`.
- **`&&` and `||` now short-circuit.** The right operand runs only when the left one does not
  already decide the result, interpreted and compiled (LLVM, JS, JIT). Both operands used to be
  evaluated every time, so `i >= 0 && i < n && NativeArray.get_u8(a, i) == 1` read out of range
  for a negative `i`, and `d != 0 && 10 / d > 1` passed `--check` (the division checker already
  treated the left side as a guard) and then divided by zero at run time. A program whose right
  operand prints or has another effect now skips that effect when the left side decides.
- A diagnostic on a `match` now underlines it from the `match` keyword; it used to start at the scrutinee whenever the `match` was not the first expression of its block. The `match` keyword's position was lost when the parser peeked the token after it, so a fix that wraps the whole `match` was also spliced in after the keyword.
- **A closure no longer frees a captured value before a builtin in tail position reads its fields.**
  A compiled closure that matched a captured value and passed the pattern's fields straight to a
  builtin as its result (`match src do Pair(a, b) -> string_concat(a, b) end`) released the
  capture first, so the builtin read freed memory. ASAN caught it in `HttpServer.tls`; on macOS
  the freed bytes usually survived. The release now waits until the call returns.
- **A user fn named like `show`, `eq`, `compare` or `hash` no longer swaps places with the
  interface method in compiled code.** A generic `fn show(r)` printed `Ok(pos)` where the
  interpreter printed `pos`; a `fn show(r : T)` took over `println` of every `T`; `fn compare`
  and `fn hash` returned the built-in answer; and `Util.eq(1, 1)` in a user `mod Util` ran
  `Eq`. Each now runs the user's fn for the user's calls and the method everywhere else, on both
  backends.
- **A module named like a stdlib module no longer loses its functions to the stdlib's.** With
  `mod List do fn sum_int(xs : List(Int)) : Int do 42 end end` in the program, compiled
  `List.sum_int([1, 2])` returned the stdlib's `3`, and so did an interpreted call to `sum_int`
  from inside the module; both now return `42`, and the rest of the stdlib `List` still works.
- **Security: an HTTP request can no longer smuggle a second request.** The request
  serializer copied the method, host, path, query and headers into the request verbatim, so
  a path such as `"/x HTTP/1.1\r\nHost: h\r\n\r\nDELETE /admin"` (from user input, say)
  sent a pipelined second request. `HttpTransport` and `HttpClient` now refuse, with
  `Refused(reason)` and before any connection is opened, a method or header name that is not
  an HTTP token, a host or header value with a CR, LF or other control byte, and a path or
  query with any byte outside RFC 3986 that was not percent-encoded (a space, `#`, a bare
  `%`, a non-ASCII byte; percent-encode values with `Uri.encode` / `Uri.encode_query`, since
  `Http.encode_query` does not); interpreted, compiled and browser builds refuse the same
  requests. `Tls.https_get` refuses such a host or path the same way, with
  `TlsWriteError(reason)`.
  The `http_serialize_request` builtin now returns `Result(String, String)`. Compiled
  programs also send the request's headers (including `Connection: close`), which the
  compiled serializer used to drop, and send `Content-Length` only for a non-empty body, as
  interpreted ones always did.
- **A NaN prints `nan` on every backend, and the interpreter's `show` no longer adds `.0`
  to `nan`/`inf`/`-inf`.** `float_to_string` went through libc's `%.12g`, which prints a NaN with
  the sign bit set as `-nan` on Linux and `nan` on macOS, and x86's default NaN (what
  `inf -. inf` produces) has that bit set where arm64's does not, so the same program printed
  `-nan` on x86 Linux and `nan` on a Mac. A NaN now prints `nan` in the interpreter and the
  native runtime (and the logger's float fields), as `--target js` already did. Separately, the
  interpreter's `show` of a Float printed `nan.0`, `inf.0` and `-inf.0`; it now prints `nan`,
  `inf` and `-inf` like compiled code.

- **Interpreted `show`, `==`, `compare` and `hash` on same-short-name types run the right impl.**
  When two modules each declared a type `Note` deriving `Show` (or `Eq`, `Ord`, `Hash`), the
  interpreter ran whichever impl registered last on both types' values; compiled code was right.
- **A non-standard HTTP verb no longer passes a `methods(...)` scope.** `Other("get")`
  was lowercased and compared as `get`, so a GET-only `IO.NetConnect` scope let it
  through; `Other(_)` now matches no scope's method list. Host-scope diagnostics also name
  the actor or function you wrote (``handler `Go` of actor `Fetcher` ``), not compiler
  names like `Fetcher_spawn` or `Fetch$B.T.fetch`, and two modules sharing a short name
  (`P1.Inner`, `Inner`) keep their own host scopes whatever order they are declared in.
- **A user module named like a stdlib module is charged for its own capabilities.** The
  capability ceiling saw through any module called `Yaml`, `Logger`, … and billed its
  `needs` to its callers; it now looks at where the module comes from, not its name.
- **`--target js` Float literals are the same double as native** (#1169). The JS emitter
  printed a `Float` literal with 12 significant digits, so `3.141592653589793`, `Math.pi()`,
  `Math.tau()`, `Math.e()` and values `opt.fold` computed (`1.0 /. 240.0`) ran as a different
  double with no warning; a folded infinity or NaN came out as `inf.0` / `nan.0` and the module
  failed to load with a `SyntaxError`. Literals now use the fewest digits (12 to 17) that read
  back as the same bits, and `Infinity`, `(-Infinity)` and `NaN` for the non-finite values.
- **`1.0 /. 0.0` stops with "division by zero" in a default compiled build.** The constant
  folder computed a `/.` whose divisor was a literal `0.0` or `-0.0`, so `--compile` printed
  `inf` where the interpreter and an unoptimised build stop. It now leaves the division to
  run time. (`--target js` still gives `Infinity` for any `/.` by zero.)
- **`ClusterAuth.verify` compares HMAC proofs in constant time, and `DataFrame.to_html` escapes
  every special character.** `verify` used `==`, whose running time leaks how much of a forged
  shared-secret proof was right; it now uses `Crypto.secure_compare`. `to_html`'s cell and header
  escaping replaced only the FIRST `&`, `<`, `>` and `"`, so a cell like `<b>x</b><script>` reached
  the page with a raw `<script>` (XSS); every occurrence is now escaped, and `'` too.
- **`Tls.server_ctx` no longer leaks its ALPN buffer** when the context is freed.
- **The event-loop HTTP server no longer drops pipelined requests** that arrive while a large
  response is still being written; they are served once the write finishes.

- **A non-standard HTTP verb no longer passes a `methods(...)` scope.** `Other("get")`
  was lowercased and compared as `get`, so a GET-only `IO.NetConnect` scope let it
  through; `Other(_)` now matches no scope's method list. Host-scope diagnostics also name
  the actor or function you wrote (``handler `Go` of actor `Fetcher` ``), not compiler
  names like `Fetcher_spawn` or `Fetch$B.T.fetch`, and two modules sharing a short name
  (`P1.Inner`, `Inner`) keep their own host scopes whatever order they are declared in.
- **A user module named like a stdlib module is charged for its own capabilities.** The
  capability ceiling saw through any module called `Yaml`, `Logger`, … and billed its
  `needs` to its callers; it now looks at where the module comes from, not its name.
- **Redeclaring `type DownReason` or `type Down` is an error, not a compiler crash.** These
  names belong to the local-monitor runtime. A top-level declaration in your entry module was
  accepted and then crashed `--compile` with an internal compiler error; it is now reported as
  `reserved_type_name`. A nested module may still declare its own `DownReason`.
- **Interpreter-mode FFI no longer needs `/opt/homebrew/lib/libblake3.a`.** Release binaries
  linked the runtime library against the libblake3 found on the machine that built them, so on
  a Mac without that file every interpreted program calling project FFI failed with "failed to
  compile runtime .so". The runtime now uses the BLAKE3 implementation bundled with March, as
  compiled programs already did.
- **`not p(n)` negates.** `not` followed directly by an operand parsed as two statements, a
  discarded `not` and the operand, so `else not p(n) end` returned `p(n)` un-negated. `not x` is now
  the prefix `!x`; `not(x)` is unchanged.
- **The build cache no longer serves a binary built from another path.** Compiling the same
  source as `/a/m.march` and then `/b/m.march` reused the first binary, whose panic locations
  and `--test` failure reports named `/a/m.march`. The entry path as written is now part of the
  cache key.
- **Compiled `==` on a newtype over a generic record compares the record.** For
  `type Wrap(a) = Wrap(Cell(a))` with `Cell` a record, compiled code compared the two `Cell`
  pointers, so equal values compared unequal; the interpreter was right.
- **A module's own function beats a later `use M.*` in the interpreter too.** With `fn f`
  declared before `use M.*` (where `M` also has an `f`), interpreted code called `M.f` and
  compiled code the module's own `f`; both now call the module's own, as the docs say.
- **`alias M, as: B` next to a declared `mod B` is a compile error** (`alias_shadows_module`).
  `B.f` meant the declared module interpreted and the alias target compiled.
- **Lemmas over a record or variant with a `String` or `Float` field are checked.** Every
  predicate over such a type (`un(mk(x)) == x` for `type N = { a : Int, s : String }`) was
  skipped as unreflectable, so an actor whose state held a String could not prove its
  rollback round trip. The field now holds a string or float value, as a parameter does.
- **A wildcard import no longer refuses ghost code in another file.** `use M.*` (or `import M`)
  of a module whose names the checker cannot list counted against every ghost function in the
  program ("`use M.*` may also bring in a `f`"), though a bare ghost call only resolves in its
  own file. It now counts only against the ghost names of the file that writes it.
- **A record-returning function's contract no longer reports a false counterexample** when
  a field's value is bound by a `let` first (`let next = c + n` then `{ count: next }` was
  refuted with `next = -1`). Simple `let`s are now inlined into a record result, and a name
  the checker cannot connect to its definition never makes a model count as a
  counterexample. `{ r with f: e }` and returning a refined record parameter unchanged are
  now proved instead of skipped.
- **Set measures over a tree and its list of children.** A `@[measure]`
  could not recurse through a `List` of child nodes, the shape a HAMT branch
  has: the termination checker refused a mutual pair over two types unless
  each type contained the other. It now accepts any cycle in which every
  call passes a strict pattern component. A set measure's body may also
  apply `elts` to a list field. And on the command line, `empty` in a set
  measure no longer resolves to a prelude function of that name, which made
  every user set measure `invalid_measure`.

- **Refinement reflection over records with type parameters.** A lemma or contract over a
  parameter typed `Pr(Int)` (`type Pr(a) = { fst : a, snd : a }`) is now checked through the
  reflected functions it calls (`sw(sw(p)) == p` is proved); it used to be skipped as
  `unreflectable-predicate`. A stage-2 proof whose solver core names no definition lists only the
  definitions its own query unfolded under `uses:`, not every one the module unfolded.

- **Bounded quantifier bodies are scoped more strictly.** Inside `forall` / `exists`, a
  measure over a call or a constructor tester whose argument mentions the binder (for
  example `elts(mk(k))`) is now refused, so the predicate is skipped rather than ever
  being encoded as one constant shared by every instance. Own abstract-predicate renaming
  and inferred-lemma substitution now also reach quantifier bodies, and `nth` is
  documented as reserved inside predicates.

- **`derive Ord` on a record compares fields in declaration order.** With two or more
  fields, the derived `compare` returned only the last field's comparison, so
  `compare({ a: 1, b: 9 }, { a: 2, b: 0 })` was `1` and sorting by `<` put records out of
  order. It is now lexicographic, as documented: the first field that differs decides. Same
  on the interpreter, native and JS.
- **`Diagnostics` and `try_finally` work on `--target js`.** A program using
  `Diagnostics.observe_crashes`, `unobserve`, `with_context` or `current_context` failed to
  compile for JavaScript, and `try_finally` (which `with_context` and `File`'s scoped helpers
  use) threw `ReferenceError` at run time. Observers now receive a report, with its context and
  the panic's location, when an error escapes `main`; the error then reaches Node as before.
  The JS report has no backtrace; the `Diagnostics` module doc lists the other differences.
- **`~H"..."` works in the browser REPL.** An HTML sigil failed with
  `unbound variable: IOList.from_strings` unless something had already loaded IOList: the
  REPL loads a stdlib module when the input names it, and a sigil names none. A sigil now
  loads the module it expands to.
- **A module-level `let` holding a function works outside the entry module.** With
  `mod Cst do let inc = fn x -> x + 1 end`, a compiled `Cst.inc(4)` printed a pointer-sized
  number natively and `[object Object]` on `--target js`, and `let g = Cst.inc` or
  `List.map(xs, Cst.inc)` passed the wrong thing along (likewise `Cst.thunk()` for
  `let thunk = fn () -> 42`). Native and JS builds now call it like the interpreter does.
- **The in-browser REPL builds with js_of_ocaml 6.5.** Built with 6.5.0, deep non-tail
  recursion (`List.map` over 20,000 elements, or a panic unwinding 20,000 calls) ran out of
  JavaScript stack on the way back up, so the build was pinned to js_of_ocaml `< 6.5`. The
  interpreter now resets the stack on return (and on exception unwind) as well as on call,
  and the pin is gone.
- **Scoped proof hints enforce their verification boundary.** `assert … by` now rejects impure or partial hints, requires every hint obligation to pass before exporting its goal, and reports unproved goals as errors under `cap verified`. Nested proofs, branch-tail case splits, reflection-disabled checking, and speculative proof-state isolation are covered by regressions.

- **On `--target js`, Int division by zero panics, and more tests run.** `x / 0` and `x % 0`
  gave `NaN` and the program went on; they now panic with "division by zero" / "modulo by
  zero", as natively. `to_string` on a record or variant with no `Show` impl now builds and
  prints what native prints (`{ x: 1, y: 2 }`), and `Check.all` property tests,
  `Process.env`, `Process.cwd` and `Process.pid` work on JS, so `--target js --test` runs them.
  A caught `panic` / `todo` carries its "panic: " / "todo: " prefix and `unreachable()` its
  native message.
- Check recursive local functions for unsafe non-tail calls inside non-recursive
  functions and actor handlers, which previously escaped stack-safety diagnostics.

- **Module functions used as values compile correctly.** A binding such as
  `let k = List.length` now retains the function definition during compilation,
  including when the binding is called with different element types.
- **Type-qualified function names fail with an actionable diagnostic.**
  `Int.to_string(5)` now explains that `Int` is a type and points to `to_string`,
  instead of passing checking and failing or producing the wrong value at runtime.
- **Endpoint generation merges equivalent unlabelled choice branches.** A bystander
  receiving the same message in either branch now shares the message constructor
  and continuation state, instead of receiving errors in generated code.

- **`==` on a recursive type with `derive Eq` works in proofs.** A function comparing values of
  such a type, and a lemma about it, can now be used in refinements. Recursion through
  `match (xs, ys) do (Cons(_, xt), Cons(_, yt)) -> f(xt, yt)` is now recognised as terminating
  too.
- **Compiled `x +. 0.0` keeps the sign of zero right** (#1185). The optimizer rewrote
  `x +. 0.0` and `0.0 +. x` to `x`, so native and JS builds returned `-0.0` for
  `-0.0 +. 0.0`, where IEEE 754 (and the interpreter) give `+0.0`. The rewrite now fires
  only for `-0.0`, the real additive identity; `x -. 0.0` still simplifies and
  `x -. -0.0` no longer does.
- **`install.sh` verifies checksums with Apple's `/sbin/sha256sum`** (#1182). With it first
  on `PATH`, the `curl | sh` install failed at "Verifying checksum" on macOS, because
  Apple's `sha256sum -c` prints usage when the checklist comes on stdin without a `-`
  operand. The installer now passes `-`.
- **Compiled `==` on tuples of different nested shapes no longer shares one helper**
  ([#1171](https://github.com/march-language/march/issues/1171)). `((Int, Int), Int, Int)`
  and `((Int, Int, Int), Int)` got the same native equality helper, so unequal values
  compared `true`. (The record half of #1171 is the record-equality fix below.)
- **A module on `MARCH_LIB_PATH` is no longer loaded just because it declares a type or
  constructor with the same name as one your code uses from its own module.** A module
  that used its own `type Tally` pulled in every other lib-path module declaring a
  `Tally`, even ones nothing referenced, and an error in any of them failed the build
  (`--check`, `--compile` and the interpreter alike). A bare name used without being
  defined in the same module still loads the modules that define it (#1183).
- **`<`, `<=`, `>`, `>=` on a type with an `Ord` impl now use it in compiled code**
  (#1172). On an enum, record, payload ADT, newtype or unboxed ADT with a derived or
  hand-written `Ord`, and in generic `when Ord(a)` code, the operators mean
  `compare(a, b) <op> 0` on native and `--target js`, as they already did in the
  interpreter. Before, native strict comparisons were always false and `<=`/`>=`
  always true, a single-field newtype compared its raw payload, an all-scalar ADT
  such as `Pair(Int, Int)` failed the native build, and JS compared the objects.
  `compare` on `Int`, `Float` and `String` (and so a derived `Ord` over such
  fields) now also builds on `--target js`.

- **A line starting with `(` after a record, a `do ... end` block or an interpolated
  string is now a new statement** (#1179), as it already was after an identifier, `)`,
  `]` or a literal. Before, `let r = { x: 1 }` followed by a `(r.x + 1)` line parsed as
  a call on the record (`not_a_function`, then `unbound_variable` for `r`), and
  `let g = do ... end` followed by a `("x")` line silently called `g`.
- **`march fmt` and `forge format` no longer replace code with `...`** (#1174). A `match`
  or `match do` in a list, tuple, record, call argument, operand or string interpolation,
  a multi-statement lambda that is not the last argument, and an `if` with a
  multi-statement branch inside another expression were written out as `...`,
  `match ...` or `match do ... end`. They are now printed in full.
- **The formatter keeps the parentheses the grammar needs** (#1175). It dropped them
  around `if`, `match`, `fn` and `|>` operands, a called `(if ...)` or `(fn ...)`, the
  operand of `-` or `!`, and a comparison inside a comparison. The output either did
  not parse or meant something else: `1 + (3 |> double)` became `1 + 3 |> double`.
- **`march fmt`, `forge format` and the language server refuse output that changes the
  program.** The formatted text is parsed again and compared with the input. If it does
  not parse, or parses to a different program, the file is left unchanged and `march
  fmt` exits 1 with a message. The check found more formatter bugs, now fixed: UTF-8
  and `${` in strings, `\r` in multi-line strings, float literals with more than 12
  digits, default argument values, `resource`, `opaque type`, `blocking` and `raises`
  extern functions, `linear let`, `p as a as b`, an interface's `requires`, `use A`
  (printed as `import A`), and multi-line sigils, whose content was re-indented. Actor
  declarations with `supervise`, `mailbox`, `@compat`, `@invariant` or `@[remote]` are
  still not printed in full, so such files are now refused instead of losing those parts.
- **`cap pure` and `cap deterministic` now reject monotonic clock reads and stdlib
  wrappers over IO.** `sys_uptime_ms()` and `System.monotonic_time()` passed both caps
  (the read needs no `IO.Clock`); they are now rejected, called directly or through any
  stdlib function that reaches them, and still need no capability elsewhere. A
  `cap pure` module may no longer declare any `needs`, and a `cap deterministic` module
  may not declare `needs IO.Clock`, `IO.Random` or `IO`: those lines let stdlib wrappers
  such as `File.read` and `DateTime.now()` through. Each is a `[pure_violation]` or
  `[deterministic_violation]` at the `needs` line (#1180).
- **`march --target js --test` runs the tests.** The output used to define the test blocks
  and never call them, so a failing test exited 0 with no output; with a `main` the tests
  were dropped and `main` ran. A program that prints did not build at all with `--test`
  (`builtin cap_dict has no JavaScript-target implementation`). The `.mjs` now runs the
  tests and prints the same report as a native test binary, takes `--verbose` and
  `--filter=`, and exits 1 when a test fails. Capability mocks work there too (#1176).
- **An output path that cannot be written is no longer an internal compiler error.**
  `march --target js -o dist/app.mjs` with no `dist/` printed "internal compiler error" and
  exited 3. `-o` now creates missing parent directories, for `--target js` and `--compile`
  alike. A path that still cannot be written, such as a directory, is an error naming it,
  with exit code 1. A source map that cannot be written is now a warning instead of being
  skipped without a word (#1181).
- **`string_to_float` (and `String.to_float`, `float_from_string`) accepts the same
  strings on every backend** (#1178): C `strtod`'s grammar with the whole string consumed,
  now written down in the language reference. On `--target js`, `"inf"`, `"-inf"` and
  `"nan"` parsed as `None` (so a TOML `x = inf` read as `0.`), blank strings as `Some(0.)`,
  and `"1.5 "`, `"0b11"` and `"0o17"` were accepted while hex floats (`"0x1p3"`) were not.
  The interpreter no longer accepts `_` separators (`"1_000"`), and native builds no longer
  accept a string with an embedded NUL or depend on the C library for `nan(...)`.
  `float_infinity`, `float_neg_infinity`, `float_nan`, `float_epsilon`, `float_is_nan`,
  `float_is_infinite` and `float_from_string` now compile for `--target js`.
- **A type named like a standard-library type of another arity works in predicates.** A
  `type Tree` of your own beside the standard library's `Tree(k, v)` made every predicate over
  it unchecked. Types of the same name and the same number of parameters still are, with a
  message saying so that now names your function.
- **No false "not checked" warning on a qualified predicate call that is checked.** A
  predicate calling `Inner.dbl(n)` was proved and still warned that it enforces nothing.
- **The editor re-checked a file nothing had changed.** A refinement's parameter whose name
  matched a user function (a theorem's `f`, say) was read as a reference to that function,
  which made the function's whole body part of its callers' dependency key; after an
  unrelated edit the LSP re-checked files that did not need it.
- Compiled record equality keeps helpers distinct for different record shapes,
  avoiding wrong comparisons and crashes when a program uses several record types.
- Refinement diagnostics preserve predicate grouping with parentheses, including
  mixed Boolean operators, arithmetic and unary expressions.

- Protocol `@[endpoints]` choices named `cancel` or `drain` no longer collide with
  generated failure-handler parameters; their offer functions typecheck normally.
- The two-node test harness now fails when a started node has no expected-output
  file, instead of silently reporting success.
- **A compiled program no longer segfaults when an unannotated `let x = None` is used as
  `Option(Float)`, `Option(())` or `Option(Option(_))`** (#1173). This includes a
  `None` stored in a record field, which crashed when the record was dropped. The
  binding is now compiled at the type it is used at. The interpreter was already
  correct.

- **A lemma that relied only on another lemma proved by induction-hypothesis rounds was never
  admitted**, although every path proved: the checker's induction rounds retried an ordinary
  lemma only when it called a group admitted in the same round, not one proved in the round
  before, so calls to it gave no facts (`lemma_unproved` on a lemma whose report showed every
  path proved).
- Functions over `Float`, `String`, records and tuples can now be used in proofs. Float
  operations stay unknown to the checker (nothing is concluded from NaN or `-0.0`); a string
  is known by its byte length, and distinct literals are distinct values; record field access,
  literals, updates and patterns, and tuple construction and patterns, all translate.
- **`--refine-infer` no longer skips programs that `--check` accepts.** A record named like a
  standard-library one (`type NodeInfo`, `type Member`) left a type error inside the
  standard library that `--check` never shows, and inference then printed only "skipped,
  the program has errors". Inference now stops on the errors `--check` stops on, and a skip
  names the first errors it stopped on.
- **`forge refine --infer` prints each proposal once.** When the project does not check as
  one unit, forge checks each file on its own and infers once over the files that check.
  Before, it inferred once per file and printed the same proposals for every file (30 times
  on a 31-file project).
- **Less `--refine-infer` noise.** A recursive group with nothing to infer near it is no longer
  noted `scc-unsupported`, and a field test such as `_.step != 0` is no longer tried on an
  `Int` or `List` value.
- **Two compiles of one project no longer risk a torn refinement verdict.** The verdict cache
  under `.march/cas/vc` wrote each entry in place, so a `march --check` reading an entry
  while another process wrote it could see half a counterexample. Entries are now written
  to a temporary file and renamed into place.
- **Compiled property tests that return `false` now fail.** `Check.all` in a compiled test
  (what `forge test` runs) treated a property that returned `false` as passing. Only a
  property that panicked or failed an `assert` was caught. Under `march test` it already
  failed. A compiled suite with such a property used to pass and now fails.
- **More function bodies can be used in proofs.** A `match` used as a value (an argument or an
  operand) is now unfolded. A divisor shown non-zero only by arithmetic, such as
  `b : {Int | b * b > 0}`, now counts. A step through `if pos(n) do … end`, where `pos` is your
  own function, is taken when the facts decide `pos(n)`.

- **The interpreter no longer runs another actor's message.** A variant, or another
  actor's message of the same name, sent to an actor ran that actor's handler under
  `march file.march`, while compiled code dropped it. The interpreter now drops it too,
  so a refined handler parameter holds in the handler body even when another actor or a
  type shares the message's name. Also, a dropped message no longer ends
  `run_until_idle()` early with later messages still queued.

- **An actor handler's fresh state literal uses its parameter refinements.** With
  `state { count : {Int | _ >= 0} }` and `on Bump(n : {Int | _ > 0})`, the result
  `{ count: state.count + n }` stayed unverified because the check at the handler's tail ran
  without `n > 0`. It now proves.
- **Lemmas can use functions that divide by a parameter, or that recurse by a metric.** A
  function with `a / b` or `a % b` is now unfolded in proofs when its own parameter refinements
  or conditions show `b` non-zero (`b : {Int | _ != 0}`, or `if b == 0 do 0 else a / b end`). A
  recursive function certified by `@[decreases]` is unfolded too.
- **`forge test` / `--lemma-test` decide theorems that use `len`.** They were `not-tested`
  with "unbound variable: len"; `len` now means a list's length or a string's byte length in
  the interpreter and in the compiled check.

- **A refined `Int` result now uses the facts before it.** `fn grow(n : {Int | _ >= 0}) :
  {Int | _ >= n}` used to stay unverified when its body was `let r = n + n` then `r`, or a
  lemma call `twice_grows(n)` then `twice(n)`, or `assert n >= 0` then `n + n`. The same facts
  already proved a call's precondition. The result is now checked with them, and a contract
  proved this way is a fact at the function's callers. Other refined result types don't use
  these facts yet.
- **Compiled test builds no longer crash on an actor whose handlers use a capability.** In a
  `--test` build (`forge test` compiled), an actor where one handler performs mockable IO and
  others don't could abort after a couple of messages with "RC underflow" or a SIGBUS. depot's
  connection `Pool` did, so every conduit test that reached Postgres crashed the run. Release
  builds were not affected.
- **`spawn` of something that is not an actor, and a supervise child line naming no actor or a
  missing state field, are compile errors.** `spawn(helper)` for a function, or `spawn(Job)` for
  a type's constructor, passed the checker and failed when compiled ("`helper_spawn` is not a
  function in scope") or at run time; a constructor with arguments was reported as a
  constructor-arity error. They are now `spawn_not_actor`, saying what the name is. A supervise
  block's `Wroker w` (no such actor) or `Worker wx` (no field `wx` in the supervisor's state)
  stopped the compiler with an internal error; the second is now `supervise_field_missing`, with
  a did-you-mean and a fix.
- **A lemma call gives its fact from anywhere it always runs.** A named `let u = l(..)`, a
  statement of a nested block, a tuple element or an earlier call's argument, or an `if`
  condition now give the theorem to what follows, as a call on its own line does. A call in a
  branch, a lambda, or on the right of `&&`/`||` still gives nothing outside it.
- **A user function or constructor named like a stdlib one works in a theorem.** A lemma
  about your own `fn unwrap` (the prelude has one) or over your own `Reply` constructor
  (`Channel.HandleResult` has one) was `unreflectable-predicate`; the call now resolves to
  your declaration, as the typechecker does. A user type named like a stdlib type (`Tree`)
  still can't be used, and the warning still says to rename it.
- **A reflected function whose `let` branches unfolds.** `let b = match l do ... end` (or an
  `if`) inside a function a theorem calls used to leave the function without equations; its
  body now unfolds once per case.
- **A lemma can use a hypothesis that calls your own function.** `fn h(g : {G | okz(_)}) :
  {Unit | okz(g)}` was `lemma_unproved`: a refined parameter whose predicate calls a reflected
  function was never assumed. It is now, in the theorem and for the recursive calls of an
  inductive proof, and a callee's `okz(_)` precondition reads the same as `okz(g)`.
- **`Random.range` (and so `Gen.int`) works for any span.** A range wider than the largest Int,
  such as `Gen.int(-4611686018427387903, 4611686018427387903)`, panicked with "attempt to
  subtract with overflow" since Int arithmetic began checking for overflow. A range wider
  than 2^52 never panicked but only produced values in its bottom 2^52. Both now draw
  uniformly over the whole span. Spans up to 2^52 give the same values for the same seed as before.
- **A hot deploy can no longer tighten an actor's contract unproved.** A state field's
  refinement, a handler parameter's and the `@invariant` were not part of the deploy schema
  (the refinements were erased, and an `@invariant` was only checked against a
  `migrate_state`). So a deploy that only strengthened one went through unchecked, and the
  new handlers' proofs rested on a fact the live actors didn't meet: a division "proved" safe
  by `count >= 1` could divide a live `count: 0`. The schema now records them, and
  `forge deploy hot` proves the running version's contracts imply the new ones, for the state
  (through `migrate_state`, or as it is when the fields are unchanged) and for each handler
  parameter. The `migrate_state` check itself now proves a correct migration and refutes a
  wrong one with a counterexample; before, it did neither, because the synthesised state type
  was ambiguous with the actor's own.

- A type variable in an error message no longer changes letter depending on whether the
  compiler's cache is warm (`Pid(b)` on a first run, `Pid(a)` after); each check now letters its
  variables from `a`.

- **Refinement proofs know that `x / -1` wraps at the smallest `Int`.** `-4611686018427387904 / -1`
  returns `-4611686018427387904` (the one place Int arithmetic still wraps), but the checker
  read it as `4611686018427387904`, so `need_pos(x / -1)` with `x < 0` (directly or through a
  reflected function) could be proved. The checker now reads `/` exactly as the program runs
  it. The reference explains why the other Int operators need no such care: since 0.7.0 they
  panic on overflow instead of returning a wrong value. A zero-argument function used as a
  constant in a predicate (`_ > limit()`) whose arithmetic overflows is no longer folded to
  the wrapped number: calling it panics, so it is not a constant.
- **Default methods work for an impl in another file.** When an `impl` lives in a
  different file from its interface, a method it takes from the interface's default was
  unbound at run time ("unbound variable: twice"). Defaults are now added once the whole
  program is loaded.
- **`use M.*` used only for an interface is no longer "unused".** An import whose only use
  is an `impl` of one of its interfaces, or a `when M(a)` constraint, drew
  `unused_import`. An import of an interface-only module that nothing uses is now
  reported.
- **A clearer warning when a type's name clashes with the stdlib's.** A function over a
  type such as `Tree`, which the stdlib's `OrderedMap` also declares, cannot be used in a
  refinement or lemma. The warning now says that and asks you to rename the type, instead
  of "not a measure or known predicate".
- **A refinement proof no longer reads `let k = f(k)` as an equation about the new `k`.**
  A `let` whose right-hand side used the name it rebinds (`let k = gt5(k)`, or a lambda
  reading `k`) gave the checker the fact `k == gt5(k)` about the new `k`, which could prove
  a false precondition. Such a `let` now gives no fact about the call.

- **A false lemma is an error, not a warning.** A lemma whose theorem is false at some
  input, such as `{Unit | n + n >= n}` at `n = -1`, was reported only as
  `lemma_unproved` unless the theorem was false at every input. The checker now runs the
  theorem on the solver's counterexample and, when it is false there, reports
  `refinement_violated` with that input.

- **`march test` with several files no longer leaks Vault state between them.** Named
  Vaults (and the Config values stored in them) lived for the whole process, so when one
  `march test` run covered several files, the stdlib's own `Vault` and `Config` doctests,
  which run once per file, saw counters and keys from the previous file and failed
  (`forge test --coverage` in a project with several test files). Each file now starts from
  a fresh interpreter runtime.

- **No more false refinement violations for container elements and passed functions.**
  When an element refinement could not be translated for the solver (for example one that
  calls an `@[opaque]` function), or when a proof stopped at a reflected call it did not
  expand, the checker could report `refinement_violated` with a made-up element value for a
  program that cannot fail. These are now reported as unverified (a skip), not violations.
- `march --check` no longer accepts a misspelled module whose member names a builtin
  (`Lsit.length(xs)`): it reports "Unknown module `Lsit`. Did you mean `List`?" instead of
  failing at run time.
- Diagnostics: the `List.filter(fn (x, y) -> …)` hint suggests a one-parameter function instead of
  a curried one; an infinite-type error no longer stacks contradictory notes; refinement errors on
  callbacks no longer show `$cb_arg`, and their guard suggestion uses the real argument.
- Diagnostics: a diagnostic's hints no longer repeat or contradict each other. A "consider
  narrowing `Cap(IO)`" hint no longer sits on an error at the same place (it contradicted
  `cap_needs`' "add `needs IO`"). An unproved lemma call is one warning, not a warning plus a hint
  saying the same thing. `send_wrong_actor` no longer restates its qualify-it advice as a note.
  `termination_unproved` no longer suggests the same exit twice, and names your own variable, not `n`.
- A parameter that only its refinement mentions (`fn f(t : {Tree | size(t) < 1})`) is no longer
  reported as unused, with a fix that broke the refinement.

- **`--target js` byte strings are fast in Safari.** Each byte access on a long string
  (`byte_at`, `byte_length`, `slice`) looked up its cached byte view by comparing strings
  with `===`, which JavaScriptCore does in time linear in the string's length, even for a
  string and itself. A game decoding a 3.5 MB world file never finished loading in
  Safari. The cache is now a `Map` keyed by the string, holding at most one string of
  each length so older V8 (which hashes long strings by length) doesn't compare them
  either.
- **`--target js`: a module-level `let` outside the entry module reads as its value**
  (#1170). A `let` in a nested `mod`, a `MARCH_LIB_PATH` module or the standard library
  printed `[object Object]`, and `Bytes.encode_base64` threw
  `TypeError: s.slice is not a function`. The interpreter and native binaries were right.
- **A top-level `fn` named like a builtin is called on `--target js`** (#1177). A user
  `fn negate` (also reached by prefix `-x`), `fn not` (also `!x`), `fn string_length`,
  `fn int_mod` and the like were replaced by the builtin, or, for the names JS also
  exposes as first-class values, made the module fail to load (`Identifier 'int_xor' has
  already been declared`). On every backend, a user `fn not` is now also called for a
  literal argument (`not(true)`, `!false`); the optimizer used to fold those as the
  builtin.

### Documentation

- **Capabilities: monotonic time and `extern`-backed stdlib modules.** The capabilities
  chapter says that monotonic time (`sys_uptime_ms`, `System.monotonic_time`) is not
  gated by `IO.Clock` but is banned under `cap pure` and `cap deterministic`, describes
  how both caps now cover stdlib wrappers, and says that the `IO.Foreign` exclusion from
  the capability upper limit covers first-party stdlib modules built on `extern`
  (`Js.Dom`, `Js.Canvas`), which a module can call without declaring `needs`; function
  `needs ()` bounds and `main`'s grant still see them (#1180).
- **Lemmas as a contract for changes.** The refinement-types chapter and the
  `march-lang`, `march-test` and `forge-search` agent skills explain how to state a law
  as a lemma in a `cap verified` module, where an unproved lemma is a build error, so a
  change that breaks the law fails the build.

## [0.7.0] - 2026-11-02

### Breaking changes

- **`Show`, `Eq`, `Ord` and `Hash` impls may not perform I/O.** The four built-in
  interfaces are bounded by `needs ()`, so a hand-written `show`, `eq`, `compare` or `hash`
  that prints, logs, reads the clock or reaches any other capability is rejected at the
  impl (`cap_bound`). Derived impls are unaffected, and no impl in the stdlib was. Move
  such work out of the impl.

- **Hot-reload ABI v5 requires a rebuilt base binary.** Per-frame routing and
  closure lifetime hooks are incompatible with older running servers. Forge
  refuses the patch before upload and explains the one-time restart requirement.

- **Int `+`, `-`, `*` and unary `-` panic on overflow instead of wrapping.** A result
  outside the 63-bit range [-2^62, 2^62) is now a runtime panic, `attempt to add with
  overflow` (or `subtract`/`multiply`/`negate`), with the same message in the
  interpreter, compiled code and `--target js`. Before, `int_max_value() + 1` was
  `int_min_value()`. A program that relied on wrapping (a hash, checksum or random-number
  mixer) must switch to the new `int_wrapping_add` / `int_wrapping_sub` /
  `int_wrapping_mul`. Derived `Hash` instances, the SIMD vector `Hash` impls and
  `Msgpack`'s int64 decoder already use them, so their results are unchanged. `/`,
  `int_abs`, `int_pow` and `int_shl` still wrap. The trap closes the refinement checker's
  overflow hole: it reasons about unbounded integers, so `x + 1 > x` "proved" even
  where `x + 1` wrapped negative. Measured cost, compiled `--opt 2`: see
  `specs/progress/2026-10-30-int-overflow-trap.md` (design decision 2026-09-29,
  `specs/plans/2026-09-28-road-to-1.0.md`).

- **`cap no_panic` now proves Int `+`, `-`, `*` and unary `-` cannot overflow.** Since
  those operators panic on overflow they are panic sites, and a `cap no_panic` module must
  show each one stays in [-2^62, 2^62) from refinements, guards and `let` values in scope
  (new error code `int_overflow`, with a value the checker could not rule out). Every Int
  the program holds counts as in range, so `x - 1` under `x >= 0` and `x + 1` under
  `x < n` pass; a bare `x + 1` on an unrefined `x` is now an error. Spell intended or
  externally bounded arithmetic with `int_wrapping_add` / `int_wrapping_sub` /
  `int_wrapping_mul`. Float arithmetic is not checked. The stdlib's one `cap no_panic`
  module, `JsonStream`, now spells its byte-offset and depth arithmetic that way (same
  results for any real input).

### Added

- **Per-function capability bounds.** A function header may declare `needs IO.Console`
  (or `needs ()`, the empty bound) after its return type. Everything the function reaches
  must be covered by the bound (`cap_bound`, naming the path), and the bound must lie
  within the module's `needs` (`cap_bound_needs`). Callers are unaffected; a callback the
  function is handed is charged to whoever supplies it, and a call to a function value
  taken from a record, list or ref is refused under a bound narrower than `IO`. Impl
  methods take bounds too. See the capabilities reference, "Per-function bounds".

- **Capability bounds on interface methods.** An interface method signature may declare
  `needs …` after its type (`fn get : a -> Int needs IO.FileRead`). Every impl of the
  method, in any module, and the interface's default body are checked against it
  (`cap_bound`, naming the interface); an impl may declare a narrower bound of its own but
  not a wider one (`cap_bound_iface`). The bound is never part of the method's type, so
  callers and `when` constraints declare nothing new. See the interfaces reference,
  "Capability bounds on methods".

- **`--reflection-parity`: check the refinement checker's reading of your functions.**
  `forge test --reflection-parity` (or `march --check --reflect-parity`) runs every
  reflected function both by its logic definition and in the interpreter, on generated
  inputs including the largest and smallest `Int`; a disagreement or a panic inside the
  function's domain fails the run, and boundary overflow is reported `overflow?`. A
  reflected function the net cannot compare is listed `not-compared` with the reason, and
  a file whose ordinary check fails is reported as a check failure, not a parity failure.
  A run that compared no input at all says `parity: NOTHING COMPARED`, and
  `forge test --reflection-parity` fails on it.
- **Logic hashes in `--dump-impl-hashes`.** A fourth column gives each reflected
  function's logic hash (`-` when not reflected); every solver query that used a
  definition names the hash in its cache key. `--reflect-deps` prints the hashes (and a
  contract hash for every function a file reaches in other files), and the language
  server (opt-in, `MARCH_LSP_REFINE=1`) uses them to re-check open files when a
  definition, a refinement contract or the reflectability of a function they rely on
  changes in another file.
- **A parameter refinement may call a reflected function** (`fn f(n : {Int | is_small(_)})`),
  and the function is still reflected.

- **Hot deploys report their running schema baseline.** Hot-reload binaries embed
  deterministic schemas and manifests, and the owner-only `SCHEMAS` query reports
  each actor's latest activated schema and release. `forge deploy hot` uses that
  baseline for the first deploy and warns when local `.prev` data is stale. Older
  servers require a saved baseline or explicit `--old-schemas`.
- **Hot reload retains routing versions for running frames and escaping closures.**
  Nested calls keep a compatible ABI through a coordinated upgrade. Actor mailbox
  boundaries admit new work to the new version; a nonreturning old frame can keep
  old versions alive and block further deployment when the version limit is reached.
  This requires HCR ABI v5 and a rebuilt base binary.

- **`String.fold_split` and `String.fold_split_ranges`: walk the fields of `split`
  without building the list.** `fold_split` hands each field to a callback, one at a
  time; `fold_split_ranges` hands over byte ranges and allocates nothing. On a
  150,000-field buffer, `fold_split` uses 4 MB where `split` uses 25 MB, and
  `fold_split_ranges` is also about 3x faster.
- **Refinement predicates can use your own functions.** A function that terminates
  structurally, has no effects, cannot fail and calls only such functions is *reflected*
  automatically: its body becomes its meaning in the logic. `if is_small(n) do
  need_small(n) end` now proves when `is_small(n)` is `n < 10`; a predicate may call a
  reflected function (`{Int | _ < inc(3)}`), and so may an argument or a `let` (`need(inc(1))`).
  Each call's definition is used once, at its arguments; an obligation that needs a second
  step is reported unverified with the new reason `reflect-fuel` (`reflect-budget` when a
  query has more than 32 reflected calls). A proof that used a definition says so in
  `--refine-report-sites=all` (`uses: is_small`). The standard library is reflected under
  the same rules. Phase 1a of `specs/2026-10-29-refinement-reflection-design.md`; see
  "Reflection: your functions in predicates" in the refinement-types reference.
- **`@[opaque]`** keeps a function's body out of the logic, so callers see only its
  declared contract. With `@[measure]` it is the error `reflect_conflict`; on a function
  that would not be reflected anyway it warns (`attribute_no_effect`).
- **`predicate_eq_structural` warning.** `==` in a refinement is structural equality; a
  predicate that uses it at a type with a hand-written `Eq` now says so.
- **The JS target (`--target js`) runs real programs: tail calls, native arrays,
  binary strings.** Self and mutual tail calls compile to loops, so deep recursion no
  longer overflows the stack. `NativeI32Arr`/`NativeU8Arr`/`NativeIntArr` are typed
  arrays with the native wrap and bounds behaviour (`set` updates in place, since RC
  is erased on JS). A `String` holding binary data keeps its exact bytes, and
  `byte_at`/`byte_length`/`slice`/`index_of` agree with native in O(1) per byte
  (`march_bytes_to_string` builds such strings from JS externs). `process_argv` returns
  Node's arguments. `march --target js -o dir/x.mjs` copies every module the output
  imports, including relative-path extern modules, into `dir/`. forge.toml
  `[package] js_entrypoint` names a separate entry file for `--target js` builds. See
  "Byte Strings" and "Int on the JS target" in
  `docs/specs/2026-06-21-march-js-backend-design.md`.
- **`--js-int-check`** (forge: `MARCH_JS_INT_CHECK=1 forge build --target js`) makes an
  Int `+ - *` result or literal outside ±(2^53 − 1) throw on the JS target, naming the
  function, to find code that needs more than 53 bits. Without it, Int `+ - *` keep the
  63-bit overflow check every backend has.
- **`int_wrapping_add(a, b)`, `int_wrapping_sub(a, b)`, `int_wrapping_mul(a, b)`:**
  explicit modulo-2^63 Int arithmetic, for code where overflow is intended (hashes,
  checksums, RNGs). `int_wrapping_add(int_max_value(), 1) == int_min_value()`.
- **`march --check --reflect-report`: which functions a predicate will be able to use.**
  One line per function of your code: `reflected`, or `no` with the first rule that
  blocks it and where (`R3:calls println (app.march:14:5)`, `R6:calls mid, which is not
  reflected`, `R4:division by b not proved`, …). This is phase 0 of refinement reflection
  (`specs/2026-10-29-refinement-reflection-design.md`): the report only, nothing uses
  reflection yet and no verdict changes. See "Which functions are reflected" in the
  refinement-types reference.
- **`--refine-report-sites=all`: every refinement obligation, any verdict.** One line per
  obligation (`proved`, `skip`, `violated`, `trusted`), with its site, kind, callee and
  predicate. The bare `--refine-report-sites` still lists only skips, unchanged.
- **`scripts/refine-oracle.sh monotone <dir>`.** A refinement-checker gate that allows
  proofs to be gained but never lost: it compares every obligation's verdict, by site,
  against a baseline over `test/native` and `stdlib`, fails on any proved obligation that
  is no longer proved or any site that appears or disappears, and lists new proofs, new
  violations and withdrawn violations for review.

- **`int_div_floor(a, b)` and `int_mod_floor(a, b)`: floor division and modulo.** The
  quotient rounds toward negative infinity and the remainder takes the divisor's sign, so
  `int_div_floor(-1, 86400)` is `-1` and `int_mod_floor(-1, 86400)` is `86399` (truncating
  `/` gives `0` and `-1`). A zero divisor panics like the other division builtins. In
  compiled code a positive literal divisor is emitted inline, not as a runtime call, so
  LLVM can strength-reduce it. `DateTime.from_timestamp` now uses them (design:
  `specs/2026-10-29-floor-division-and-const-divisors-design.md`).

- **`march --check --termination-report FILE`** prints one line per recursive function
  in your code, with how it recurses: structurally on a component, on an `Int` metric
  that a guard bounds (`fib`) or does not (`down(n - 1)` with an `n == 0` exit),
  lexicographically, through a lambda or a function value, or with no metric at all
  (`spin(n)`). It is a report only and changes no verdict. It is the first step of
  termination checking (`specs/2026-10-26-termination-checking-design.md`).
- **`@[decreases(e, ...)]`: a termination metric for a recursive function.** The checker
  proves with the solver that the metric stays at least 0 and falls at every recursive
  call (several components are compared left to right, as for Ackermann's
  `@[decreases(m, n)]`). An annotated function whose metric is not shown to fall gets a
  `termination_unproved` warning with a counterexample (`down(n - 1)` with an `n == 0`
  exit: `e.g. n = -1`), an error in a `cap verified` module. Unannotated recursion is
  never warned about; `--termination-report` checks it too, with the first `Int`
  parameter as the default metric (`fib` is `cert=metric`). A metric outside the
  fragment (a local, a `Float`, a bare list) is an `invalid_decreases` error.
  `--refine-report`'s `by kind:` line counts `termination` obligations when there are
  any. A proved metric licenses the induction hypothesis (next entry).
- **`march --refine-infer` (and `forge refine --infer`) now also proposes
  `@[decreases(...)]`** for a recursive function the checker could not show to
  terminate. It tries at most 8 candidate metrics per cycle (each `Int` parameter,
  `b - i` for a counter climbing to a bound, `len(xs)`, and pairs of those), and
  proposes one only when every recursive call proves it decreases:
  `fn up(n : Int) : Int do if n >= 100 do 0 else up(n + 1) end end` gets
  `@[decreases(100 - n)]`. `--refine-infer-apply` writes the attribute in front of the
  `fn` and re-checks; a metric for a local `fn` is shown but not written.
  `--termination-report` lists what the search found (`infer` lines), and an editor
  quick fix adds the metric a `termination_unproved` diagnostic names. A plain
  `--check` never searches.
- **An unknown function attribute is warned about** (`unknown_attribute`), with a
  did-you-mean: `@[decrease(n)]` used to be ignored in silence.
- **Refinements: a recursive function's return refinement can now use itself at its
  recursive calls (the induction hypothesis), when its recursion is proved to
  terminate.** `fn sum_to(n : {Int | _ >= 0}) : {Int | _ >= 0}` with body
  `if n == 0 do 0 else n + sum_to(n - 1) end` is proved, and so is a caller's
  `need_nn(sum_to(k))`; both used to be skipped. The hypothesis needs a `structural` or
  `metric` certificate for the cycle and for every recursive function it calls, and a
  recursive call whose preconditions are all proved. A cycle of several functions is
  accepted all together or not at all. A function that may never return
  (`fn loopy(x : Int) : {Int | _ < 0} do loopy(x) end`) gets no hypothesis, so its
  contract stays unproved. That includes a function that calls a diverging one through
  an `alias`, a `use` or `import`, an interface method's `impl` (including one a
  builtin runs: string interpolation `"${e}"`, `to_string` and `println` run `Show`,
  `to_json`/`from_json` the Json codecs, `own` the `Drop` impl) or a top-level `let`
  lambda, and one that calls a name the checker cannot resolve (listed on the
  `--termination-report`'s new `unresolved:` line). A `match` on a parameter after
  `let xs = Cons(0, xs)` (or any other rebinding of it) is not structural recursion. Data type returns (`{List(Int) | len(_) == n}`), element
  returns (`List({Int | _ > 0})`) and a local `fn`'s element return use it at a call to
  themselves. Separately, a call inside arithmetic in a return expression
  (`1 + len2(t)`) now carries the callee's proved contract, as a bare call or a
  `let`-bound one already did.
- **Refinements: a definer passed through to `Map.filter` proves its return.**
  `fn mfilt(m, keep : k -> v -> Bool[p], cmp) : Map(k[p], v[p]) do Map.filter(m, keep,
  cmp) end` is proved, and so are its callers' demands. The callee's `p` and the
  caller's `p` were confused because they are spelled the same.
- **Refinements: a two-argument lambda may capture the caller's variables.**
  `filt(a, fn (k, v) -> v > k + n)` gives a relation over the caller's `n`, read with
  `n`'s own refinement, as a one-argument lambda already could. A captured name that
  equals a parameter of the callee, or a slot binder, stays the caller's.
- **Refinements: a return that is a `let`-bound call is proved from the callee's
  return.** `let r = a(x)` then `r` (or `r + 1`) now proves `b`'s `{Int | _ > 0}`
  when `a`'s return is proved or `@[assume]`d, as the bare tail `a(x)` already did.
  Chains of such `let`s work. An unproved return, the function's own, or a cycle's
  is never used, and a binding is dropped when its name or a name its call mentions
  is rebound before the return.
- **Refinements: `--refine-infer` / `forge refine --infer` propose this month's
  shapes.** Inference now proposes the contracts the checker learned to prove in
  October:
  - a return relating the result to a parameter (`inc(x : Int) : {Int | _ > x}`, read
    off the body's tail);
  - two-argument abstract refinements (`keep : k -> v -> Bool[p]` with
    `Assoc(k[p], v[p])`);
  - a relation between two container slots that a caller demands
    (`Assoc({x : Int | true}, {y : Int | y > x})`);
  - each key and value slot of a `Map` (`Map(String, {Int | _ > 0})`);
  - `Deque.Deque(a[p])` for a filtering wrapper;
  - fold accumulators with a parameter or `0 - 1` initial value, or in a `fold_right`
    step.

  Fixed on the way, all inside inference:
  - every applied abstract (`Bool[p]`) proposal failed its own re-check and was
    reverted (exit 3);
  - relational candidates were never ordered weakest-first;
  - a slot's trivial `true` goal could make a vacuous proposal look useful.
  Plain `--check` is unchanged.
- **Refinements: `SortedSet.fold` and `OrderedMap.fold` carry accumulator invariants.**
  The parametricity check now matches a record-typed parameter (`{cmp: …, tree: …}`)
  field by field, so `need_nn(OrderedMap.fold(m, 0, fn (a, _k, _v) -> a + 1))` is proved
  (it was a `parametric-source-unproved` skip), as is a user fold over a record
  parameter. `OrderedMap.filter` still carries no entry fact: its public type is an
  anonymous record, which has no element slots.
- **Refinements: `Map`'s own functions keep a refined map's facts.** `Map.insert`,
  `get`, `get_or`, `remove`, `keys`, `values`, `merge`, `map_values` and `singleton`
  are annotated with their generic types, and an opaque container (`ptype` /
  `opaque type`) whose representation hides its parameters now counts as a source for
  the parametric element rule. So `need_vals(Map.insert(m, "b", 5, cmp))` with `m :
  Map(String, {Int | _ > 0})` is proved, `Map.insert(m, "b", 0, cmp)` is a skip, and
  `one_pos(Map.get(m, "a", cmp))` is proved. Nothing new is assumed: the bodies are
  checked parametric. A too-weak declared map through these functions is now reported
  like a too-weak list through `List.reverse` (a violation). `Map.empty()` is not a
  source yet.
- **Refinements: `HashMap.filter` keeps what its predicate says.** It is now
  `@[assume] fn filter(m : HashMap(k, v), pred : k -> v -> Bool[p]) : HashMap(k[p],
  v[p])`, the `Map.filter` recipe: `need_vals(HashMap.filter(m, fn _k -> fn v -> v >
  0))` against `HashMap(String, {Int | _ > 0})` is proved, as are key demands and a
  key/value relation; a weaker lambda is an `abstract-refinement-too-weak` skip. The
  entry fact is assumed (one `trusted` postcondition), and property tests in
  `test/stdlib/test_hash_map.march` check it at run time.
- **Refinements: `Map.filter` keeps what its predicate says.** `Map.filter(m, pred,
  cmp)` is now `pred : k -> v -> Bool[p]` returning `{Map(k[p], v[p]) | subset(keys(_),
  keys(m))}`, so `need_vals(Map.filter(m, fn _k -> fn v -> v > 0, cmp))` against
  `Map(String, {Int | _ > 0})` is proved, as are a key demand and a relation between
  key and value (`fn k -> fn v -> v > k` into `Map({x : Int | true}, {y : Int | y >
  x})`); a weaker lambda is an `abstract-refinement-too-weak` skip. The entry fact is
  ASSUMED, like every other `Map` contract: `@[assume]` on a function whose return
  has element refinements now assumes them (one `trusted` postcondition per entry in
  `--refine-report`, accepted under `cap verified`), and a property test in
  `test/stdlib/test_map.march` checks it at run time. The input map's own element
  facts are not carried through, and `Map`'s other functions (`insert`, `remove`,
  `get`, `merge`, `map_values`), `HashMap.filter` and `OrderedMap.filter` carry no
  element fact yet.
- **Refinements: two-argument abstract refinements.** A callback of two arguments
  can define an abstract refinement `p` of two, and the return can relate two
  sibling slots through it:
  `fn filt(a : Assoc(k, v), keep : k -> v -> Bool[p]) : Assoc(k[p], v[p])`, the
  shorthand for
  `keep : ({x : k | true}) -> ({y : v | true}) -> {Bool | _ == p(x, y)}` returning
  `Assoc({x : k | true}, {y : v | p(x, y)})` (both spellings are accepted; with a
  one-argument `p`, `Assoc(k[p], k[p])` is still two separate slot facts).
  The body proves the return (`keep(k, v)` is `p(k, v)`); at a call `p` is what the
  passed lambda, `let`-bound lambda, named predicate, or a callback parameter that
  itself defines a two-argument `p` computes, so
  `need_pos(filt(a, fn (_k, v) -> v > 0))` and
  `need_arel(filt(a, fn (k, v) -> v > k))` are proved and a weaker lambda is an
  `abstract-refinement-too-weak` skip. A parameter can carry the relation too, read
  at the call's actuals when it also names another parameter of the callee. A
  callback chain ending in a concrete `{Bool | _ == e}` is not a contract (nothing
  checks the callable passed for it yet), and a lambda that binds one name twice
  (`fn (x, x) -> …`, `fn k -> fn k -> …`) instantiates nothing.
  Malformed signatures are `abstract_refinement_misuse` errors: `p` applied to
  only some of the callback's arguments, `p` on a single slot (`Assoc(k, v[p])`,
  fix `Assoc(k[p], v[p])`; this includes `List(Int[p])` under
  `Int -> Int -> Bool[p]`, which used to apply `p` to the last argument only and
  was silently inert), one argument at two types, a container that is not
  entry-shaped, or one `p` at two arities. `(a, a) -> Bool[p]` stays a parse
  error, whose message now says the tuple is ONE argument and writes
  `a -> a -> Bool[p]`. See "Two arguments" under abstract refinements in the
  refinement types reference.
- **Refinements: relational element refinements.** A slot predicate may name a
  sibling slot's binder, relating the two components of every entry:
  `Assoc({x : Int | true}, {y : Int | y > x})` reads "each entry's value exceeds
  its key". A construction owes the relation once per entry
  (`need_arel(ACons(5, 2, ANil))` is a violation naming the entry `(5, 2)`), a
  `match` gives its binders the relation (`ACons(k, v, _) -> need_gt(k, v)` is
  proved), and a declared relation implies a demand on fewer slots
  (`Assoc({x : Int | x > 0}, {y : Int | y > x})` meets `Assoc(Int, {Int | _ > 0})`).
  Before, the sibling name was a free variable, which gave false violations
  (that projection, with `x = -1`) and undecided skips. A relation the checker
  cannot hold per entry (a constructor carrying one of the related values without
  the other, a container-typed slot, a slot inside a nested container) is warned
  `refinement_unchecked` and ignored. A relation does not flow through a
  polymorphic call (a recorded skip). See "Relational element refinements" in the
  refinement types reference.
- **`march --refine-infer` proposes every refinement the checker can verify,
  module-wide.** Beyond the sign contracts `--refine-suggest-all` proposes, it
  finds element refinements (`xs : List({Int | _ > 0})`, element and tuple
  returns), relational preconditions (`i : {Int | _ < n}`, taken from the demand a
  callee makes), abstract refinements for `filter`-shaped helpers
  (`pred : a -> Bool[p]` with `List(a[p])`, `Option(a[p])` or `partition`'s pair)
  and fold accumulator invariants. Candidates are mined from the program, every
  proposal is proved by the real checker and must help some caller, and a
  precondition that would break an existing caller is refused with that call.
  `--refine-infer-json` emits JSON v1. `--refine-infer-apply` writes the
  proposals, re-checks, and reverts everything (exit 3) if the result differs
  from the prediction; `--refine-infer-diff` previews them; `forge refine --infer
  [--diff|--apply]` runs it over the whole project as one checked unit, so a caller
  in another file counts, passes `--apply-public` / `--allow-caller-violations`
  through, and names every file it could not infer for (`--fixpoint` is now an
  alias). The editor offers
  "Infer refinements for `f`" / "in this file" with identical edits, and
  `--refine-report --refine-infer` adds the if-applied ledger line.
- **TLS uses post-quantum key exchange by default.** Every client and server context
  offers the hybrid X25519MLKEM768 first (classical X25519 / P-256 / P-384 / P-521 after
  it), so sessions with a peer that supports it are safe from record-now, decrypt-later
  attacks. Needs OpenSSL 3.5+ linked; an older OpenSSL keeps its default groups and
  handshakes still succeed. New: `Tls.negotiated_group(conn)`, `Tls.is_post_quantum(conn)`,
  `Tls.post_quantum_available()`, and `Tls.set_groups(ctx, groups)` to override the list
  (e.g. require post-quantum).
- **Post-quantum cryptography: `MlKem` (ML-KEM-768, FIPS 203) and `MlDsa` (ML-DSA-65,
  FIPS 204).** `MlKem.keypair()`, `encapsulate(pk)` -> `(ciphertext, shared_secret)` and
  `decapsulate(sk, ct)` give two parties a 32-byte secret no quantum computer is known to
  recover; `MlDsa.keypair()`, `sign(sk, msg)` (hedged), `sign_deterministic` and
  `verify(pk, msg, sig)` sign and check. Seeded variants (`keypair_from_seed`,
  `encapsulate_with_coins`) reproduce published vectors. Backed by the vendored, portable-C
  mlkem-native / mldsa-native (no OpenSSL needed); the compiled and interpreted backends run
  the same code, and the outputs match OpenSSL's byte for byte.
- `march --compile --static` builds a self-contained executable: on Linux a fully
  static binary that runs in a `scratch` image (musl hosts such as Alpine; refused on
  glibc), on macOS one that loads nothing outside `/usr/lib` and `/System`. A missing
  static library is an error naming the package to install, and the compiler checks
  the finished binary before keeping it. See "Static binaries" in the tooling docs,
  including how a static binary finds TLS certificates.
- **Refinements: a lambda passed for an abstract refinement may now have a real
  body.** `List.filter(ys, fn y -> is_pos(y) && y < 100)`, an `if` or a `match`
  on a Bool, `fn y -> gt(y, 0)` (a several-parameter helper with a proved
  `{Bool | _ == e}` return, its arguments substituted) and calls to `let`-bound
  lambdas are read as the exact predicate they compute, so
  `sum_pos(List.filter(ys, fn y -> is_pos(y) && y < 100))` is proved where it was
  an `abstract-refinement-uninstantiated` skip. A too-weak skip now prints what
  the lambda was read as (`` `fn y -> is_pos(y) || y < 100` (read as
  `y > 0 || y < 100`) ``), and a declined body names the construct it could not
  read. A helper with refined parameters is inlined only where those are proved
  at the call (`fn y -> y > 0 && weird(y)` is read; `fn y -> weird(y)` is not).
- **Refinements: every parameter of a multi-parameter lambda now gets its element
  fact.** `List.zip_with(xs, ys, fn (x, y) -> need_pos(x) + need_pos(y))` with
  both lists `List({Int | _ > 0})` is proved, as are
  `sum_pos(List.zip_with(xs, ys, fn (x, y) -> x + y))`,
  `List.fold_left(xs, 0, fn (acc, x) -> acc + need_pos(x))` and
  `List.sort_by(xs, fn (a, b) -> need_pos(a) < need_pos(b))`; before, only a
  one-parameter lambda received one and each of these was a skip (an error
  under `cap verified`). A fold's accumulator still gets no fact, a lambda with
  a refinement-annotated parameter gets none, and a fact naming one of the
  lambda's own parameters is not given.
- **Refinements: an abstract refinement may be negated and combined in an element
  slot.** `fn rej(xs : List(a), pred : a -> Bool[p]) : List({a | !p(_)})` (also
  spelled `not(p(_))`) is accepted where it was a hard
  `abstract_refinement_misuse` error, its body is checked, and
  `sum_nonpos(rej(ys, fn y -> y > 0))` is proved. A slot may combine `p(_)` with
  `&&`, `||`, `!` and ordinary predicates (`{String | p(_) && len(_) > 0}`), sit at
  a concrete base (`List(Int[p])` for `f : Int -> Bool[p]`), and an accumulator
  helper's own `acc : List(a[p])` parameter is now checked inside the definition
  that declares `p`.
- **Refinements: a scalar demand on a call that returns one of its own inputs is
  now checked through the callee's arguments.** `need_pos(Option.unwrap_or(o, 1))`
  with `o : Option({Int | _ > 0})` is proved: by parametricity the result is
  either an element of `o` or the default, and both are positive. The same holds
  for a nested call, `Option.unwrap_or_else(o, fn () -> 1)`, an element of a
  list literal, `List.fold_left(xs, 1, fn (acc, x) -> x)`, an annotated `let`,
  `need_pos(List.head(xs) + 1)` and a return tail
  (`fn f(o) : {Int | _ > 0} do Option.unwrap_or(o, 1) end`); each was an
  `unreflectable-subject` skip (an error under `cap verified`). An argument that
  fails the demand (`Option.unwrap_or(o, 0)`) is a `parametric-source-unproved`
  skip, never a violation, since whether it is returned depends on the data. A
  fold's accumulator still gets no fact, and a demand that names another
  parameter (`_ < len(xs)`) is not traced.
- **Refinements: a local `fn` with a container return now lends it to its later
  calls.** Inside a block, `fn two(n : {Int | _ > 0}) : List({Int | _ > 0}) do
  [n, n + 1] end` followed by `sum_pos(two(k))` is proved, as is a `let ys =
  two(k)` used later and a top-level function whose tail is the local's call:
  once every tail of the local is proved, its declared element refinement is a
  fact at each later call in the block (the same rule a top-level function
  follows). A local that is not proved, is shadowed by another of the same name,
  or whose return names a captured variable lends nothing. A local's scalar
  return tail (`fn f(p) : {Int | _ > 0} do Option.unwrap_or(p, 1) end`) is now
  checked through its sources, as a top-level one's is.
- **Refinements: `List.partition` carries its predicate into both halves.** It
  now declares `(List(a[p]), List({a | !p(_)}))`, proved on its own definition
  side, so after `let (pos, neg) = List.partition(ys, fn y -> y > 0)` both
  `sum_pos(pos)` and `sum_nonpos(neg)` are proved (a single-arm tuple `match`
  works the same way); before, each was an `unreflectable-subject` skip, an
  error under `cap verified`. Any function may declare a tuple of element-refined
  containers as its return: every tail is now checked component by component
  (such a return used to be accepted and never checked), and a destructured call
  to it carries each component's fact. Only `let`/single-arm `match`
  destructuring carries a component; `partition`'s behaviour is unchanged.
- **Refinements: a demand on a fold's result is checked as the accumulator's
  invariant.** `need_nn(List.fold_left(ys, 0, fn (acc, _x) -> acc + 1))` is
  proved: the initial value meets `_ >= 0`, and the step, assuming it of `acc`,
  keeps it. The same holds at a return tail (a running maximum
  `: {Int | _ >= 0}`), for `List.fold_right`, the curried `Enum.fold`,
  `Enum.reduce` (its elements are the base), a step using a refined capture or
  the element's own refinement, and any user-written function generic in its
  return variable with a callback that consumes it; each was a
  `parametric-source-unproved` skip (an error under `cap verified`). A failing
  half is a skip, never a violation, with its own reason:
  `accumulator-base-unproved` (`0` for `_ > 0`) or `accumulator-step-unproved`
  (`acc - x` for `_ >= 0`). A callee that can make a value of the variable
  itself, or is `@[trusted]`/`@[assume]` or an `impl` method, gets nothing. A
  relational return (`: {Int | _ >= lo}`) is not traced yet.
- **Refinements: a bare `filter(...)` and the `Enum`/`Iterable`/`Range` filters
  carry their predicate.** `Prelude.filter` (what a bare `filter` is),
  `Enum.filter`, `Enum.take_while` and `Iterable.filter` now declare
  `List(a[p])`, `Enum.find` and `Iterable.find` declare `Option(a[p])`, and
  `Range.filter` declares `f : Int -> Bool[p]` returning `List(Int[p])`, each
  proved on its own definition side. So `sum_pos(filter(ys, fn y -> y > 0))`
  and `one_pos(Enum.find(ys, fn y -> y > 0))` are proved where each was a
  `parametric-source-unproved` skip (an error under `cap verified`). The four
  rewritten filters keep their order and results; they now share
  `List.filter`'s single-pass body and run about 35% faster compiled.
- **Refinements: list-building fold accumulators.** An element demand on a
  fold's result is now the accumulator's invariant too:
  `sum_pos(List.fold_left(pos, [], fn (acc, x) -> Cons(x, acc)))` is proved
  (the initial `[]` meets `List({Int | _ > 0})`, and the step, assuming `acc`
  does, conses a positive `x` onto it), as are `List.fold_right`, the curried
  `Enum.fold`, a nested fold and a declared `List({Int | _ > 0})` return; each
  was an `unreflectable-subject` skip (an error under `cap verified`). It is not
  specific to folds: any call whose declared return is a bare type variable
  (`fn pick(c, x : b, y : b) : b`) is checked through its sources when its
  value must meet an element refinement. A step pushing an unrefined element
  is an `accumulator-step-unproved` skip, an initial list that fails it an
  `accumulator-base-unproved` skip. A curried step's inner parameter
  (`fn a -> fn x -> …`) now gets its element refinement while the step is
  checked, so `need_pos(Enum.fold(pos, 1, fn a -> fn x -> a + x))` is proved.
- **Refinements: an annotated fold accumulator is checked, assumed and
  carried.** `List.fold_left(ys, 1, fn (acc : {Int | _ > 0}, _x) -> acc + 1)`
  states the invariant: the annotation is now an obligation of its own (the
  initial value must meet it, and the step must keep it given an accumulator
  that does), and when it holds `acc` assumes it inside the step and the call's
  result carries it, so `let s = List.fold_left(…)` then `need_pos(s)` is
  proved with no demand on the call. Before, the annotation was silently
  neither checked nor assumed. A failing initial value or step is an
  `accumulator-base-unproved` / `accumulator-step-unproved` skip (never a
  violation; an error under `cap verified`), and the annotation is then not
  assumed. A `cap verified` module with an annotated accumulator that does not
  hold, and no demand on the fold, used to be accepted and is now rejected.
  Same parametricity gates as the demand rule; a one-parameter lambda keeps
  the pass-site check, and an annotation on the element parameter is still
  neither checked nor assumed.
- **Refinements: element refinements see into `List(a)` (and other container)
  constructor fields, and `Deque.filter` carries its predicate.** In
  `type Dq(a) = Dq(Int, List(a), List(a))`, `Dq(1, [0 - 1], [])` against
  `Dq({Int | _ > 0})` is now a refinement violation (it was an
  `unreflectable-subject` skip), a positive construction is proved, and
  `match d do Dq(_, f, b) -> …` gives `f` and `b` the element refinement. The
  same holds for a field `Option(a)`, `Result(a, Int)` or any other variant
  type whose arguments are bare parameters. `Deque.filter` now declares
  `pred : a -> Bool[p]` and returns `Deque(a[p])`, so
  `sum_pos(Deque.to_list(Deque.filter(d, fn y -> y > 0)))` is proved where it was
  a `parametric-source-unproved` skip. It filters the deque's two lists in
  place instead of rebuilding it from a list: same elements, same order, about
  2x faster compiled. A field that holds a parameter any other way
  (`List(List(a))`, `List((k, v))`, `Int -> a`) is still a recorded skip.
- **Refinements: a container return that names a parameter is a fact at the
  call.** `fn below(n : Int) : List({Int | _ < n})`, once its tails are proved,
  carries `_ < 10` at `below(10)` and `_ < k` at `below(k)`, so
  `sum_small(below(10))` (or `let ys = below(k)` with `k : {Int | _ <= 10}`) is
  proved, and `sum_lt5(below(10))` is a violation; before, every such call was an
  `unreflectable-subject` skip, an error under `cap verified`. Only variables,
  literals and linear arithmetic over them are substituted, and a stored fact is
  dropped when a name it mentions is rebound. A recursive call is read at its own
  arguments (`clamp(t, n)` inside `fn clamp(xs, n) : List({Int | _ <= n})`), and
  tuple components and block-level `fn`s whose return names only their own
  parameters work the same way. A call whose fact names a caller variable that
  nothing constrains (`sum_small(below(n))`, `n : Int`) is a skip, not a
  violation.
- **Refinements: the collection folds carry the accumulator invariant.** A
  demand on the result of `Map.fold`, `Set.fold`, `HashMap.fold`,
  `Array.fold_left`, `RRB.fold`, `RRB.fold_left`, `Deque.fold_left` or
  `Deque.fold_right` is now checked as the accumulator's invariant, as for
  `List.fold_left`: `need_nn(Map.fold(m, 0, fn (acc, _k, _v) -> acc + 1))` is
  proved (it was an `unreflectable-subject` or `parametric-source-unproved`
  skip, an error under `cap verified`), and a step that can break the demand is
  an `accumulator-step-unproved` skip. `NativeArray`'s and `Seq`'s folds stay
  skips, as do `SortedSet.fold` and `OrderedMap.fold` for now (their record-typed
  collection parameter is not yet seen through).
- **Refinements: `Hamt.fold`, `Enum.scan` and `Queue` now carry what the checker
  can prove through them.** Their signatures were unannotated, so no demand
  could pass through them; they now declare the types they already had.
  `need_nn(Hamt.fold(h, 0, fn acc -> fn _k -> fn _v -> acc + 1))` and
  `sum_nn(Enum.scan(ys, 0, fn acc -> fn _x -> acc + 1))` are proved as
  accumulator invariants, and a queue built from a refined list keeps its
  elements' refinement through `to_list`, `peek_front`, `peek_back`,
  `push_back` and `push_front` (`sum_pos(Queue.to_list(Queue.from_list(pos)))`
  is proved). Each was a skip before (an error under `cap verified`). Not yet:
  a parameter typed `Queue.Queue({Int | _ > 0})` or `Deque.Deque(…)` gives no
  element fact.

### Changed

- **Hot reload refuses a patch that changes a reflected function's body when a proof used
  it**: a caller's precondition was discharged by unfolding that body. Redeploy with a
  restart, or mark the function `@[opaque]`. A reflected function no proof unfolded can
  still be hot-patched.

- **`@[measure]` now insists on reflection, and follows calls.** A `@[measure]` that is not
  reflected is the error `invalid_measure`, naming the first reason, including through a
  function it calls (a measure whose `Nil` arm calls a function that prints, panics or
  loops was accepted before). Measures with several parameters, or with a `Bool` or list
  result, are now accepted and reflected; one-parameter `Int` and set measures keep their
  axioms exactly as before. A Bool measure discharges (it used to skip every use).

- **JS output computes compound values as statements.** A `let` bound to a match or a
  let chain, and a match arm that binds, used to become an immediately invoked closure
  per expression; they are now plain statements assigning the result. Herald's renderer
  runs about 3× faster on the JS target (Eclipse: ~90 ms to ~29 ms a frame).

- **Termination: `@[diverges]`, actor handlers and `cap total`.** Mark a function meant
  to run for ever `@[diverges]` (an accept loop, a frame reader, a ticker): it files no
  termination obligation, never gets the induction hypothesis, and neither does a cycle
  that reaches it; `--termination-report` lists it as `cert=diverges` and lists the
  callers that may diverge through it, which do not have to repeat the attribute.
  `@[diverges]` together with `@[decreases]` or `@[measure]`, or a measure calling a
  `@[diverges]` function, is a `diverges_conflict` error. The report also names an actor
  handler that may not return for a message (`handler Counter.Spin may not return`);
  `send(self(), …)` is not recursion. A module that declares the new `cap total` must
  prove every function terminates (`main` and `@[diverges]` functions exempt): anything
  else is a `termination_unproved` error, including a function in a recursive cycle with
  a `@[diverges]` one that is not marked itself, and a call on a known type
  (`"${Box(n)}"`, `show(Box(n))`) whose `impl` may not terminate. The standard library's 23 event loops
  (`ClusterNode`, `NetKernel`, `NodeCall`, `PeerReader`, `Csv`, `File`, `SessionNode`,
  `Topology`, …) carry `@[diverges]`, and a test keeps new ones from landing unmarked.
  `termination_unproved` on an `n == 0` exit with a negative counterexample now notes
  the `n <= 0` repair, which the editor offers when asked (it changes what the program
  does, so it is not a machine fix and `forge fix` never applies it), plus "mark
  `@[diverges]`".

- **Refinements: the `@[measure]` termination check now covers mutual recursion.** Two
  measures that call each other in a cycle, `ma(Z) -> mb(Z) -> ma(Z) + 1`, were accepted,
  because only a measure's calls to itself were checked. They are now `invalid_measure`
  unless every call in the cycle passes a component of a parameter of one type, or of
  types defined in terms of each other.
  `--termination-report` gains a certificate column (`cert=structural` or
  `cert=unproved:<reason>`), and it lists a function that calls a value of a non-positive
  type such as `type Fix = Fix(Fix -> Int)`.
- A parameter list or pattern that binds the same name twice is now a compile
  error (`duplicate_binder`): `fn (a, a) -> …`, `fn two(a, a)`, a multi-head clause
  such as `fn pick(0, a, a)`, and patterns like `(a, a)` or `Pair(x, x)`. Such
  programs used to be accepted, and the interpreter and compiled code disagreed
  about which value the name meant (`fn (a, a) -> a` applied to `(1, 2)` gave `1`
  interpreted and `2` compiled). Rename one binder or use `_`; to match equal values,
  bind two names and compare them in a `when` guard. Shadowing across scopes
  (`fn a -> fn a -> a`, a match arm rebinding a parameter) is unchanged.
  `march --explain duplicate_binder` has the details.
- A compiled program that uses `Compress.Zstd` or `Compress.Brotli` on a build host
  without that library now fails to compile with a message naming the package to
  install, instead of building a binary whose codec returns `Err("... not available")`
  at run time. Each codec is linked only when the program uses it, so a gzip program
  loads zlib alone.
- A compiled program now loads OpenSSL only when it uses TLS, and zlib/zstd/brotli
  only when it uses `Compress`: a hello-world depends on libc alone, where it used to
  need six libraries. `--hot-reload` builds still link the whole runtime.
- `SessionNode.run_cluster` and `SessionNode.run_cluster_hosted` take a `fingerprint`
  argument after `session` (the generated `cluster_<Role>` runners pass the
  protocol's); pass `""` to check nothing.
- **Stdlib: the collection folds declare their types.** `Map.fold(m : Map(k, v),
  acc : b, f : b -> k -> v -> b) : b`, likewise `HashMap.fold`; `Set.fold(s :
  Set(a), acc : b, f : b -> a -> b) : b`; `Array.fold_left(v : PVec(a), acc : b,
  f : b -> a -> b) : b`; and the callback of `RRB.fold` / `RRB.fold_left` (`f : b
  -> a -> b`), `Deque.fold_left` (`f : b -> a -> b`) and `Deque.fold_right` (`f :
  a -> b -> b`), which were unannotated. These are the types the folds already
  inferred, so well-typed callers are unaffected and nothing runs differently.

### Fixed

- **An impl method in a nested module was charged nothing for the helpers it calls.**
  The capability checks (the module ceiling, `main`'s grant, per-function bounds) resolved
  a local reference from an impl method or interface default body against the wrong
  scope, so in `mod B`, an `impl Show(T)` whose `show` called a `pfn log` that prints was
  not charged `log`'s `IO.Console`. It is now.

- **A type of yours with a constructor named like another type's no longer breaks
  refinement checking of that other type.** Declaring, say, `type Mb = Some(Int) |
  None` used to make the refinement checker model every built-in `Option` value with
  an `Int` payload, so checks involving `Option` were skipped, and the standard
  `Option` functions were never unfolded in such a program. Each type now keeps its
  own constructors; a `Some(…)`, a `match` arm or an `is_Some(x)` refers to the
  constructor of the type the checker knows the value has, and is skipped (never
  guessed) when that type is not known. Because the typechecker currently treats two
  types of the same name in different modules as one type, the checker also skips
  constructor facts about any type whose name another module (or a built-in type)
  shares; several such facts used to be "proved" although the program could violate
  them at run time.
- **A `refinement_unverified` hint re-labelled `reflect-fuel` or `reflect-budget` now
  names that reason** instead of the first attempt's.
- **`cap no_panic` accepted a division by a `let` that rebinds its own name.** In
  `let d = d - 1` followed by `10 / d`, the checker read the binding as the equation
  `d = d - 1`, which no integer satisfies, so `d != 0` was vacuously proved and the
  division by zero at `d = 1` went unreported. A `let` whose right-hand side names
  the variable it binds, or names a variable rebound later, is no longer used as an
  equation.

- **The refinement checker sent `-2^62` to Z3 as `+2^62`.** An Int literal equal to
  `int_min_value()` was printed `(- -4611686018427387904)`, because negating it in the
  compiler wrapped back to itself; Z3 read that as 2^62. Any VC mentioning the literal
  got the wrong number, which could make its assumptions contradictory and its goal
  vacuously proved.

- Generated topology offers select the accepting work's compatible version before
  creating a session endpoint. Saved user closures and running sessions retain their
  original versions; incompatible captured layouts produce a restart diagnostic.
- `--compile-so` again writes and restores manifest/schema sidecars when used without
  `--hot-reload`, including Forge's entry-file discovery builds.
- Hot-deploy restart replay preserves complete migration chains and their helper
  versions, so baseline-initialized actors can cross multiple state changes safely.
  An invalid saved dependency refuses its batch and dependent suffix. Signed rollback
  with a reverse state migration is covered by an end-to-end continuity test.
- A migrated actor's graceful shutdown uses its current-version `on_stop`, including
  callback-only hot patches. A state-changing activation without a compatible
  replacement callback is refused.
- Sandboxed hot-reload builds diagnose a missing `IO.FileWrite` grant. Reload storage
  remains subject to the existing OS filter; read-only queries remain available.
- Hot-deploy persistence failures detected before publication leave code and schemas
  unchanged. An unexpected persistence commit failure after publication stops the
  process with a diagnostic rather than acknowledging an undurable deployment.

- In the interpreter (and so in `march test` and the REPL), `String.split` with a
  repeating multi-byte separator returned the wrong fields: `String.split(",,,,",
  ",,")` gave `["", ",,"]` instead of `["", "", ""]`, which compiled code already
  returned.
- **`println` and `print` write a string's bytes on the JS target.** Under Node a string
  holding binary data (raw bytes) printed each byte's UTF-8 encoding; it now writes the
  bytes, as natively. `march_string_bytes(s)` (exported by `march_runtime.mjs`) gives an
  extern a String's bytes as a `Uint8Array`.
- **Matching a tuple of strings against literals works on the JS target.** A tuple
  field's type is erased there, so `match (model, view) do ("bulwark", 0) -> … end`
  switched on the string's (absent) constructor tag and never matched.
- **On the JS target a `let` local named like a module function is the local.** It was
  emitted as that function's closure (`{ o with x: px }` stored a closure when the module
  also had `fn px`).
- **Bytes built from byte values are those bytes on the JS target.** `Bytes.from_list` and
  `Bytes.from_hex` with bytes ≥ 0x80 (via `byte_to_char`) gave each byte's UTF-8 encoding,
  shifting every later byte offset (Herald's font data drew glyphs a pixel off).
- **`let x = match t do (a, _) -> a end` on a tuple works on the JS target.** The
  compiler's non-exhaustive default was emitted after the tuple's one branch and
  overwrote `x` with a "non-exhaustive pattern match" throw.
- **A JS build ignores another module's `main`.** `--target js` now emits only what the
  entry's own `main` reaches, so a library module with its own `main` (a game's desktop
  entry beside its browser one) no longer fails the build with "extern ... cannot be
  called on the JavaScript target".
- **A module with JS-module externs compiles natively.** An `extern "./x.mjs"` block gave
  its functions native symbols like `./x.mjs_fn`, so any native build that loaded the
  module (say, a library's browser backend) failed in clang even when nothing called them.
- Every `march --compile` on a musl host (Alpine) failed since 2026-10-12: the
  runtime's scheduler included `<execinfo.h>`, which musl does not have. It is now
  guarded as the rest of the runtime guards it (no symbolised fatal-fault frames on
  musl).
- **A record or variant whose only refinements are on container elements is now
  checked when it is built.** With `type Box = { n : Int, xs : List({Int | _ > 0}) }`,
  `{ n: 10, xs: [0 - 5] }` was accepted with no obligation at all, even under
  `cap verified`, because a constructor was only checked when some field had a
  refinement of its own (`n : {Int | _ > 0}`). A record literal, a `{ r with … }`
  update and a variant application such as `W([0 - 5])` for
  `type W = W(List({Int | _ > 0}))` now check every element slot (`List`, `Option`,
  `Map` values, nested lists). A bad element is a refinement violation, or a recorded
  skip (an error under `cap verified`) where the checker cannot decide it, such as a
  value passed through a generic call like `Map.singleton`. A slot that names another
  field (`xs : List({Int | _ < n})`) stays a recorded skip. The same holds for an
  actor message: `on Push(xs : List({Int | _ > 0}))` let the handler body rely on
  `xs`'s elements while `Push([0 - 1])` was never checked; that construction is now
  a violation. An actor `init` state literal whose field set another record shares
  now has its element slots checked as well.

- **`List.range_step` with a zero step no longer hangs.** `List.range_step(5, 0, 0)`
  recursed on the same value forever (interpreted and compiled); with `start <= stop`
  it returned `[]`. `step` is now `{Int | _ != 0}`, so a literal zero is a compile-time
  refinement error, and a zero the checker cannot see panics with
  `List.range_step: step must be non-zero`, as `Range.new_step` already did.

- **`Range.to_list` and `Range.each` with a zero step no longer hang.** A range is a
  plain record, so `{start: 5, stop: 0, step: 0}` bypassed `Range.new_step`'s check and
  the walk never advanced. Every Range function that walks a range (`to_list`, `each`,
  `map`, `filter`, `reduce`, `reverse`, `all`, `any`, `sum`) now takes
  `{v : IntRange | v.step != 0}` (`Range.IntRange` is the new name for the
  `{start, stop, step}` record; records are structural, so literals still fit), and
  `to_list`/`each` panic with `Range.to_list: step must be non-zero` /
  `Range.each: step must be non-zero` for a zero the checker cannot see.
  `Range.new` and `Range.new_step` return that refined type, so
  `Range.to_list(Range.new_step(3, 0, -1))` is proved.

- **`Control.chunks` with a size of 0 or less no longer hangs.** `Control.chunks(hex, 0)`
  never advanced its offset and a negative size walked it backwards, both forever.
  `size` is now `{Int | _ > 0}` (as `List.chunks` already was), and a size the checker
  cannot see panics with `Control.chunks: size must be positive`. This includes an
  empty artifact with a size of 0, which used to come back as one empty chunk.

- **`List.chunks` with a size of 0 or less no longer hangs.** It already had
  `size : {Int | _ > 0}`, so a literal 0 was a compile-time error, but a size the checker
  could not see made `split_at(lst, 0)` return the same list forever. It now panics with
  `List.chunks: size must be positive`, including on an empty list.

- **`Duration.format` of the smallest Int no longer recurses forever.** A negative
  duration was formatted as `"-" ++ format(Duration(-ms))`, and `-ms` of the smallest
  Int is itself, so it looped interpreted and overflowed the stack (SIGBUS) compiled.
  It now splits the value into seconds and milliseconds before negating, so every
  Int formats exactly: `Duration.milliseconds(-4611686018427387904)` is
  `"-7625142226 weeks, 1 day, 15 hours, 36 minutes, 27 seconds, 904 milliseconds"`.
  Output for every other value is unchanged.

- **Refinements: a value-creating function used as a value no longer counts as
  parametric (a false proof).** The check that a generic function cannot make a value
  of its type variable looked only at what it CALLS, so a function that creates one
  (an interface method `fn dflt : Int -> t`, a decoder, an extern) went unnoticed when
  it was passed as an argument, `let`-bound, or stored in a record. For example,
  `fn sneak(xs : List(v), _d : v) : List(v) do Cons(apply1(dflt, 1), xs) end` was proved
  to keep a `List({Int | _ > 0})` positive while running it put `-5` in the list. Every
  name a body mentions is now checked. No standard-library or test-corpus proof was
  lost.
- **Refinements: a `let`-bound list literal keeps its length.** `let t = [1, 2, 3]`
  then `List.head(t)` or `Stats.mean(t)` was an `unconstrained-subject` skip while
  `List.head([1, 2, 3])` proved; the binding now records `len(t) == 3` (any
  Cons/Nil chain ending in `Nil`, `[]` included), retired when `t` is rebound. This
  was half the user-code skips in a 67-program corpus sweep
  (`examples/stats_basic.march`).
- **Refinements: `Cons(h, t)` is known to be one longer than `t`.** `need_ne(Cons(x,
  t))`, `let ys = Cons(x, t)` then `need_ne(ys)`, and `List.nth`'s own recursive call
  `nth(t, n - 1)` inside a `Cons(h, t)` arm were skipped; `len`'s defining equation
  now applies at call arguments, `let`s and `match` arms, and all three prove. The
  one skip inside `stdlib/list.march` is gone.
- **Refinements: an `elts && len` list return is lent whole.** A function proved to
  return `{List(a) | subset(elts(_), elts(xs)) && len(_) == len(xs)}` gave a direct
  caller neither half: the call site translated the conjunction for one measure and
  dropped all of it. Each proved conjunct is now lent on its own.
- **Refinements: `List.length(e)` as an argument or a `let` means `len(e)`.** The
  `len` alias worked in guards only, so `need_nn(List.length(xs))` was
  `unreflectable-subject`, and `let n = List.length(xs)` then `if i >= 0 && i < n do
  List.nth(xs, i)` was a `partial-conjunct` skip. Both prove now, under the alias's
  existing gate (the stdlib's own `List.length`, not withdrawn).
- **`String.slice` with a negative start no longer reads out of bounds in wasm-compiled programs.**
  The wasm runtime's `march_string_slice` did not clamp a negative `start` and read before
  the string's buffer; it now clamps exactly like the native runtime and the interpreter
  (negative start -> 0, start past the end -> empty, negative length -> 0, over-long length
  stops at the end).

- **Refinements: a module-qualified container keeps its element fact.** `d :
  Deque.Deque({Int | _ > 0})` and `q : Queue.Queue({Int | _ > 0})` were no element
  source, so `sum_pos(Deque.to_list(d))` and `sum_pos(Queue.to_list(q))` were
  `parametric-source-unproved` skips, and so was `sum_pos(Deque.to_list(dfilter(d,
  fn y -> y > 0)))` for a user `dfilter : … -> Deque.Deque(a[p])`. A qualified name
  `M.T` now resolves to its declaration when exactly one module declares `T` and `M`
  names it; all three are proved. An ambiguous `T` is still unknown (a skip).
- **Refinements: a recursive local `fn` proves its element return through its own
  self-call.** `find_index`'s shape, a local `go(lst, i : {Int | _ >= 0}) :
  Option({Int | _ >= 0})` whose tails are `None`, `Some(i)` and `go(t, i + 1)`, was
  three `unreflectable-subject` skips (`return of go`, `return of` the enclosing
  function, and the `Some(i) -> need_nn(i)` use). A self-call with a structural
  argument (`t` from `Cons(h, t)` of `lst`) now carries the declared return, the rule
  a top-level function already had, and only after the local's return is proved with
  it, so a `Some(0 - 1)` tail is still a violation and lends nothing. The same holds
  for a recursive local returning `List({…})`. `--refine-infer` now proposes the
  `Option` return.
- **Refinements: a `List.filter` lambda may capture the caller's variables.**
  `fn small(xs : List(Int), n : Int) : List({Int | _ < n}) do List.filter(xs, fn y
  -> y < n) end` was an `abstract-refinement-uninstantiated` skip at its return, and
  `small(ys, 10)` an `unreflectable-subject` skip at the call. Both are proved now,
  and so is `sum_lt10(List.filter(xs, fn y -> y < k))` with `k : {Int | _ <= 10}`.
  An abstract refinement's lambda may mention a local of the call (a parameter,
  `let`, lambda parameter or `match` binder); the element fact names it and is
  read in the caller's scope. A module-level name is still declined, and so is a
  `let`-bound lambda or result whose captured variable is rebound before its use.
  A capture over an unconstrained variable (`fn y -> y > m`, `m : Int`) is now a
  `solver-undecided` skip instead of `abstract-refinement-uninstantiated`.
  `--refine-infer` now proposes the `small` return.
- **Refinements: a length contract on a list return is now checked whatever the body
  looks like.** `fn f(xs : List(Int)) : {List(Int) | len(_) == len(xs) + 5} do xs end`
  used to pass with no error and no obligation in `--refine-report`: only a body that
  was a constructor or one `match` on a parameter was checked. A bare variable, a
  `let`, an `if`, a call or a `match` on anything else is now checked tail by tail, so
  that false contract is reported (`but f([]) returns [].`) and the true
  `len(_) == len(xs)` is proved. A mixed `elts(_) == elts(xs) && len(_) == len(xs)`
  contract now proves too, where it used to be undecided. A list or datatype return
  contract the checker cannot prove is a recorded skip, and inside `cap verified` it is
  now an error (it used to pass silently there). A refined return the checker does not
  model at all, such as a guarded clause, is a recorded skip instead of nothing.
- **Refinements: return contracts compose through calls.** A return whose tail is a
  call now uses the callee's proved (or `@[assume]`d) return:
  `fn b(x : {Int | _ > 0}) : {Int | _ > 0} do a(x) end` proves from `a`'s
  `{Int | _ > 0}`, through any number of hops. It was an `unreflectable-subject` skip
  before. A function never uses its own unproved return this way, so self-recursive and
  mutually recursive tails stay skipped. A relational return lent at a call
  (`inc(x) : {Int | _ > x}`) now brings the caller's facts about its arguments with it,
  so `need_pos(inc(n))` with `n : {Int | _ >= 0}` is proved (it was
  `solver-undecided`). **Soundness:** a named return binder (`{r : Int | r > x}`) is now
  renamed apart before the arguments are substituted. Before, `inc(r)` with a caller
  variable `r` read `r > r`, and that false assumption "proved" any demand on the call.
  `--refine-infer` now proposes returns along such a chain (`a` and `b` both get
  `{Int | _ > 0}`). Its probes also lend only proved returns, as the real check does,
  so `--refine-infer-apply` no longer fails its re-check ("did not match the
  prediction") on a program with an unproved declared return. A parameter refinement that
  names an unrefined sibling (`k : {Int | _ > x}`) no longer sends z3 a malformed query
  when a return is checked. That return used to be skipped silently; it is now decided.
- **`--refine-infer` no longer proposes a precondition that only makes the demanding
  branch dead.** In `if j >= n do v else Array.set(v, j, …) end`, `n : {Int | _ <= j}`
  "proved" the `Array.set` index by making the `else` unreachable. A precondition
  whose closed sites are closed only that way is now rejected as `vacuous-branch`
  (printed by `--refine-infer`, `rejected[].reason` in `--refine-infer-json`). A
  precondition that genuinely proves a site still counts every site it closes. On
  `test/native` the one accepted proposal (this one) is gone. A plain `--check` is
  unchanged.
- **Refinements: a lambda or helper that binds one name twice is no longer read as a
  predicate.** `let h = fn (a, a) -> a > 0` then `List.filter(xs, fn y -> h(y, 1))`
  was read as `y > 0`, and a function `two(a : Int, a : Int) : {Bool | _ == (a >
  0)}` lent `two(y, 1) == (y > 0)` at a call; which argument the body's `a` names
  differs between the interpreter (the first) and compiled code (the last), so both
  are now declined (`abstract-refinement-uninstantiated`, or no postcondition fact).
- **`--refine-suggest-all` no longer proposes a precondition that breaks a caller.** The
  suggester re-checked only the target function, so for `go(n : Int) = need_pos(n)` with
  `caller() = go(0 - 5)` it proposed `n : {Int | _ > 0}` and reported "discharges all", although
  applying it turns `caller` into a refinement violation. Probes now include every caller in the
  unit; such a proposal is reported as `refused (caller-violation)` with the call it would break.
  A hypothesis is also judged site by site (it must prove something, break nothing and create no
  violation), and one that makes the parameters unsatisfiable is rejected.
- The in-browser REPL (stdlib "Try it" pages, playground, landing page) now runs a
  pasted doc transcript one `march> ` line at a time and ignores the expected-output
  lines between them. Pasting a transcript whole used to evaluate it as one block and
  print the value of its last line, the transcript's own expected output, which on
  Sort.html made `Sort.heapsort_by` look as if it dropped the largest element.
- `march --compile` no longer serves a cached binary that was linked under a different
  host library probe: whether the build host has OpenSSL, zstd or brotli decides what
  the binary links and whether its zstd/brotli codecs work, and is now part of the
  build cache key.
- A hot deploy that changed an actor's state no longer hands an actor spawned by
  not-yet-redeployed code (such as a closure `main` built) an old-layout state to run
  the new handlers on, which read garbage fields and could crash: the state is now
  migrated from the version of the code that built it before the actor's first
  message.
- On macOS, `forge deploy hot` now finds a patch's `migrate_state`: it looked for the
  `__migrate_<Actor>` symbol with `nm -D`, which lists nothing for a Mach-O library,
  so every deploy that changed an actor's state was refused as missing its migration.
- Two nodes built from different versions of a protocol no longer form a session
  through `<P>_Run.cluster_<Role>` and find the skew mid-session: each role registers
  its protocol fingerprint beside its endpoint, and a peer with a different one, or
  none (a node built before the check), is refused with `Err(Connect(...))` before the
  session forms, as the direct runner already refused it at the hello.
- `--hot-reload` programs built with `--cap-sandbox` now keep their reload and observe
  sockets when they withhold `IO.NetListen`: the reload server's listener is bound
  before the sandbox is installed instead of racing it on its own thread, and the
  observe socket starts before the install instead of after it (where its bind was
  always refused). An over-long reload socket path is now refused instead of silently
  truncated.
- **Refinements: a correct call under a condition the checker cannot read is no
  longer a violation.** With `k : {Int | _ <= 100}` and
  `xs : List({Int | _ < k})`, `if small(k) do need_lt5(xs) else 0 end` (where
  `small(k)` is `k < 5`) was reported violated with the example `k = 6`, a value
  that never reaches the call; so were a call inside a `Some(3) ->` arm, after an
  arm whose failure the checker does not record, and in a later `match do` cond
  arm. These are now skips, as the same call with a plain `Int` argument already
  was. An `Int` literal arm (`3 ->`) now records that the scrutinee is 3 (and,
  past an unguarded one, that it is not), so such a call can be proved. The
  same false violation through a `Bool` local (`let ok = k < 5; if ok do …`) is
  fixed too: such a local is read as its comparison in a guard (so the call,
  and the plain `Int` twin `if ok do n5(k)`, are now proved), and a local the
  checker cannot pin down (`let ok = small(k)`) makes the call a skip.
- **Refinements: a pattern binder spelled like a name its element refinement
  mentions no longer proves anything.** With `xs : List({Int | _ < n})`,
  `match xs do Cons(n, _) -> need_neg(n)` gave the new `n` the fact `n < n`, a
  contradiction, so `need_neg(n)` was proved (and accepted under `cap verified`)
  although `g(5, [3])` passes 3. `let n = hd(xs)` through a parametric head had
  the same hole. Such a binder now gets no fact from the slot.

- **Refinements: a local `fn`'s container return is checked.** A block-level
  `fn bad(n : Int) : List({Int | _ > 0}) do [n, 0] end` filed no obligation for
  its tails, so it was accepted silently, even under `cap verified`, although
  `bad(5)` returns a list holding 0. Every tail element is now an obligation, as
  for a top-level function: the `0` is a violation. `--refine-audit` already
  called this position enforced; it now is.
- **Refinements: a recursive combinator that recurses with a DIFFERENT
  predicate no longer proves its abstract element return.**
  `fn filt(xs, pred : a -> Bool[p]) : List(a[p])` whose body recursed as
  `filt(t, fn y -> true)` (or passed a swapped or rebound callback) had its
  return proved by the structural induction hypothesis, so a caller's
  `sum_pos(filt(ys, fn y -> y > 0))` was reported proved while the result could
  hold `-3`. The hypothesis now applies only when every predicate position of
  the recursive call receives the function's own, unshadowed parameter (an
  alias such as `let q = pred` is declined too). The hole predates the tuple
  returns above for single-container returns; the tuple form had it from the
  start.
- **Refinements: an interface method's result no longer counts as parametric.**
  `fn pick(o : Option(a), d : a) : a` returning `dflt(1)`, where the only impl of
  `dflt : Int -> t` is written at `Int` and returns -5, was accepted as generic
  in `a`, so `need_pos(pick(o, 1))` was proved (and `cap verified` compiled it)
  although `pick(Some(3), 1)` returns -5; the element rule had the same hole
  (`sum_pos(mk(pos))` with `mk` consing `dflt(1)`). A call to an interface
  method whose result mentions a type variable, including a non-creating
  `t -> t` and one adopted from a single `impl`, now makes the caller
  non-parametric: those demands are skips.
- **Refinements: a callback parameter's own refinement annotation is no longer
  assumed when a demand on the call's result is checked.**
  `need_pos(List.fold_left(pos, 1, fn (acc : {Int | _ > 100}, x) -> acc - 50))`
  was proved from the unchecked annotation (`List.fold_left([5], 1, …)` is
  -49); it is now a skip.
- **Refinements: a named function passed as a callback lends its declared
  return only when its own preconditions are met.** With
  `fn dec2(a : {Int | _ > 100}, _x : Int) : {Int | _ > 0} do a - 50 end`,
  `need_pos(List.fold_left(ys, 1, dec2))` was proved (and `cap verified`
  compiled it) although `List.fold_left([5], 1, dec2)` is -49: `dec2`'s return
  holds only when `a > 100`, and nothing checked what `fold_left` passes it.
  The same held for an element position (`fn g(_a : Int, x : {Int | _ > 0})`
  over an unrefined list), for `List.map` with a named function, and for a
  callback parameter passed on. A refined parameter of the named function must
  now follow from what the callee guarantees at that position (the demand on
  the accumulator, or the list's element refinement); otherwise the demand is
  a skip naming the unmet precondition.
- **Refinements: a recursive helper's element return is no longer trusted when
  its own recursive call skips a precondition.** A helper such as
  `pfn go(lst, acc : List({Int | _ > 0})) : List({Int | _ > 0})` that recursed
  as `go(t, Cons(f(h), acc))` with an unproved push recorded only a skip at that
  push, yet its return (by structural induction) and every caller's demand were
  reported proved. The induction now needs every element precondition of the
  recursive call PROVED; a skip or a violation there leaves the return unproved
  and its callers unproved with it. The same held for an abstract slot
  (`acc : List(a[p])`, pushing without testing `pred`, or pushing an element of
  another list): such a push is now an `unconstrained-subject` skip (or, on the
  branch where `pred` rejected the element, a violation) and lends nothing.
- **Refinements: a caller's own abstract refinement is no longer mistaken for the
  callee's.** A caller declaring its own `p` that passed a list to a callee slot
  such as `xs : List({Int | p(_) == false})` had the callee's `p` read as its
  own, so the call was reported proved whatever predicate it passed; a slot shape
  not read at a call is now an `abstract-refinement-uninstantiated` skip, and a
  `!p(_)` slot is instantiated with the callee's predicate.
- **Refinements: a return value bound inside a `match` arm or `let` under a
  parameter's name no longer proves a false return contract.** In
  `fn g(n : {Int | _ < 0}, p : Option(Int)) : {Int | _ > 0}` with the arm
  `Some(n) -> if n > 5 do 0 - 7 else 1 end`, the checker read the parameter's
  `n < 0` and the arm's guard `n > 5` as facts about one `n`, and the
  contradiction "proved" the `-7` tail, so `cap verified` accepted it
  (`g(0 - 1, Some(10))` returns -7). `Some(n) -> n` with a refined parameter `n`
  was proved the same way. The inner binding is now kept apart: the first is a
  violation, the second a skip. The same fix covers a lambda's tail inside a
  demanded call, a function passed where a container return is expected, and a
  lambda inside the returned call that captures the inner binding
  (`Some(n) -> ap(1, fn z -> n)`).
- **Refinements: a container that hides a type parameter inside another type no
  longer passes element checks vacuously.** For `type Wrap(k, v) = Wrap(List((k, v)))`,
  `fn mk() : Wrap(Int, {Int | _ > 0}) do Wrap([(1, 0 - 5)]) end` was counted
  *proved* and `need(Wrap([(1, 0 - 5)]))` filed no obligation at all. Such a
  construction is now a recorded `unreflectable-subject` skip naming the
  constructor and the hiding type (an error under `cap verified`), and the
  function's element return is no longer trusted at its call sites.
  The same applies to a self-reference whose type arguments are permuted or
  nested (`type T(a, b) = … | N(T(b, a))`). A `match` binder at such a field no
  longer inherits the outer container's element facts, which had produced a
  false proof.
- **Element refinements that name a parameter no longer prove false contracts.**
  A slot like `xs : List({Int | _ < n})` was read in whatever scope it reached,
  so the refinement checker proved calls and functions that break it, and
  `cap verified` compiled them: `need_lt(ys, 10)` was proved from a caller's
  unrelated `let n = 1000`; a return tail under `let n = 100` was checked
  against the local `n`; `xs`'s fact survived `let n = 0`; `List.map(xs, fn n ->
  …)` gave the lambda's `n` a fact about itself; and a demand was read under a
  lambda parameter of the same name. The slot is now read at the call's
  arguments (`need_lt(ys, 10)` demands `_ < 10`, so a correct
  `need_lt(ys, 200)` with `ys : List({Int | _ < 5})` is no longer a false
  violation; a demand naming a caller variable no fact constrains, such as
  `need_lt(ys, k)` after `k`'s fact was retired, is a skip rather than a
  violation), and each of the other shapes is a recorded skip. Two related
  shapes are skips too: a record field's or an expected codomain's element
  refinement naming another field or parameter, and a lambda return expression
  that mentions a name bound inside the lambda (`fn y -> let k = 0 - 5; k`
  was proved against a caller's `k : {Int | _ > 0}`).

### Documentation

- **The compatibility policy now says the in-memory layout of values, strings
  included, is not part of the 1.0 promise.** C code reaches strings only through
  `march_ffi.h` (`march_slice`, `march_str_new`), and a check keeps that header from
  exposing the string struct, so short strings can later be stored inline without
  breaking anyone.
- **What March 1.0 will promise, in writing.** New pages: [Compatibility &
  Deprecation](docs/compatibility.md) (what a 1.x release keeps working, including the
  cluster control plane's release format and messages; `@[deprecated]` and stdlib
  stability tiers are marked as planned), [Supported Platforms](docs/platforms.md)
  (tier 1: darwin-arm64, linux-x86_64, linux-aarch64; Intel macOS is tier 2; Windows,
  WASM and JS are tier 3), and one claim page each for
  [deploys](docs/claim-deploys.md), [capabilities](docs/claim-capabilities.md),
  [performance](docs/claim-performance.md) and
  [refinement types](docs/claim-refinements.md), each with its assumptions, what it does
  not claim, and which CI checks defend it and which are still planned. A new
  [Capability Threat Model](docs/capability-threat-model.md) replaces three pages that
  disagreed: `docs/capability-audit.md` no longer says an undeclared builtin call is only a
  warning (it has been an error since 2026-08-06), and the provable-sandbox design notes
  that per-function grants were removed on 2026-08-13.

- **Every public stdlib function is documented, and about 1,500 doc examples have a Try it
  button.** 468 undocumented public functions now have docs, and 1,240 more functions gained
  `march>` examples that are checked natively and in the browser REPL. 87 modules (was 32)
  opt into Try it. Functions that do IO, use the network or actors, or live in modules the
  browser cannot load get plain usage snippets instead. Several wrong docs were corrected
  along the way, such as the stability claims for the sorts.

- **An upgrade guide for 0.6.0.** `docs/upgrading-to-0-6-0.md` covers the two
  security fixes, the `send_wrong_actor` check and the RFC 3986 `Uri` changes. The
  landing page and the toolchain examples now name v0.6.0.

- **The refinement-types page makes the October features easy to find.** It has a dated
  "What's new" box, contents entries for relational element refinements, one- and
  two-argument abstract refinements, fold accumulator invariants and module-wide
  inference (`march --refine-infer` / `forge refine --infer`), a table of the new surface
  forms under Syntax, and a Limitations list of the known gaps (for example `Map`'s
  other functions and `HashMap.filter` carry no element fact yet). The skip-reason table
  now lists all sixteen reasons, and the page says that `fn (a, a) -> …` is a
  `duplicate_binder` type error. The relational element refinements section and the
  two-argument abstract refinements part are rewritten around one running example, with
  checked examples for building, matching and projecting an entry.

## [0.6.0] - 2026-10-17

### Highlights

0.6.0 is a short release: two security fixes and two small breaking changes,
three days after 0.5.0. Read **Security** and **Breaking changes**
before upgrading. Every change is listed in full in the sections after them.

- **Better crash reports.** In a compiled program, the crash report now gives
  the file and line of the `panic` that caused it. Each backtrace frame names
  the function as written in the source, on Linux as well as macOS.
  `Diagnostics.observe_crashes` lets a program see every crash that nothing
  else handles.
- **The in-browser REPL can use the whole standard library.** It also handles
  deep recursion, and it downloads a tenth as much as before. 249 runnable
  "Try it" examples on the stdlib pages are checked in CI against the native
  REPL and the browser REPL.
- **The release archives can compile programs again.** The v0.5.0 archives
  were missing the vendored C libraries.

### Security

- **`Uri.merge_strict` rejected too few `..` segments.** A reference such as
  `../../../etc/passwd` merged against a base path `/a/b/c` was accepted. If
  you use `merge_strict` to check untrusted relative references, upgrade.
- **`HttpTransport.request` checks the certificate on `https://` URLs.** The
  simple request functions used to reject `https://` URLs or risk sending them
  over a plain socket. They now use TLS with SNI and verify the certificate.

### Breaking changes

- **Sending one actor's message to another actor's pid is a compile error**
  (`send_wrong_actor`) when the pid's state type is a different record from the
  state of the actor that owns the message. Code that compiled under 0.5.0 and
  dropped the message silently at run time is now rejected. Send it to the
  right pid. Two actors that share a handler name are caught by the same check.
  Rename one of the handlers.
- **`Uri.parse` and `Uri.merge` follow RFC 3986 for relative references.** A
  string without a scheme is now read as a path unless it starts with `//`, so
  `Uri.parse("../d")` no longer has host `..`. Merging keeps the leading `/`.
  Code that relied on the old results gets different values.

### Known issues

The four known issues listed for 0.5.0 are still open:

- **Each hot deploy keeps one patch `.so` mapped until the node restarts.**
- **A coordinated type-signature change can still reach a running caller.**
  Restart for signature changes.
  (`specs/todos/2026-10-13-hcr-coordinated-sig-change-running-caller-frame.md`)
- **Two nested types with the same short name are one type to the checker.**
  Give the types distinct names.
  (`specs/todos/2026-10-13-same-short-name-nested-types-unify.md`)
- **A function from another module used as a value fails to compile.** Wrap it
  in a lambda (`fn xs -> List.length(xs)`).
  (`specs/todos/2026-10-13-other-module-fn-as-value-undefined-symbol.md`)

### Added

- **Compiled crash reports say where the panic was called, and name every frame.**
  A `Diagnostics` crash report's `location` is now the exact file and line of the
  `panic`, `todo` or `unreachable` call in compiled programs, as it already was
  interpreted. Compiled backtrace frames now give each function's source name (no
  more `$lam0__…`), file and definition line, on Linux as well as macOS: the
  compiler records the program's functions in a small table instead of relying on
  the symbols the executable exports.

- **"Try it" on 33 stdlib pages, and documentation examples are now checked.**
  String, Json, Uri, Crypto, Regex, Task, Vault and 12 more modules have runnable
  examples (249 "Try it" examples in all, up from 107), and every one is verified
  against both the native REPL and the in-browser REPL in CI, so a documented result
  that drifts from the real one fails the build. Converting them corrected dozens of
  wrong examples (for instance `String.split(s, "")` splits into bytes, not "returns
  the whole string"). Actor's module example is now a complete program you can run.
  The browser REPL now accepts `|>` pipes and a `main` that takes `Cap(IO)`.

- **`Diagnostics`: observe crashes the runtime owns.** `Diagnostics.observe_crashes`
  registers a callback that receives a `CrashReport` (kind, message, backtrace, the
  failing actor, and context) for every panic nothing handles, in an actor or in
  `main`, before the supervisor restarts the actor or the process exits.
  `Diagnostics.with_context` attaches request or job metadata that the report
  carries even though the panic unwound past it. Observers run in registration
  order. One that panics is skipped without changing the outcome, and a panic caught
  by `__try_call` or a test is not reported. Interpreted backtraces have file and
  line; compiled ones name the functions on macOS (Linux needs a later change), with
  no line yet. It is vendor-neutral: an error-service integration such as Sentry
  is a package built on top.

- **"Try it" on the stdlib API reference.** On march-lang.org/docs/stdlib, the
  examples of the modules that opt in (`-- doc: try` in the module header, or a
  ```` ```march try ```` fence) have a **Try it** button that opens a REPL sidebar and runs
  the example, one result per line as in the docs. The REPL loads on the first click,
  so the pages stay fast. 107 examples across 14 modules (List, Option, Http, Path,
  HashMap, ...) to start. `forge doc --try-it` generates the same buttons.

- **The in-browser REPL can use the whole standard library, and reports what it
  can't do.** Modules load the first time you use them, so `HashMap`, `Uri`, `Csv`
  and about a hundred others now work on the playground and cookbook pages (197 of
  the 210 stdlib doc examples run in the browser, up from 63) without slowing startup.
  Modules that need a file system, sockets, processes or the cluster runtime say so
  instead of failing obscurely. The browser REPL's `Int` is 32-bit, so a result that
  would overflow it is reported, where it used to silently give a wrong answer
  (`65536 * 65536` was `0`).

- **The in-browser REPL can clear the screen without forgetting your definitions.**
  Every REPL on the site (playground, landing page, cookbook sidebar) has a **clear**
  button, `:clear` and Ctrl+L, which wipe the screen and keep what you defined, next to
  **reset**, which also forgets it. The cookbook sidebar previously had neither.

### Changed
- **The stdlib API reference loads much faster.** Every page inlined a sidebar listing
  all 2,964 entries of every module, and fetched the whole search index on load, so a
  page was about 400 KB plus a 424 KB index download. The sidebar now lists the modules
  and expands only the one you are reading, and the search index loads when you first
  open search: a page is now 60-95 KB (8.3 MB for all 133 pages, down from 50.5 MB).

- A compiled program whose scheduler is about to resume a corrupt or freed
  green-thread context now stops with a `march_sched[BUG]: dispatch of pid N
  ... with a context it did not save` line (the pid, the saved stack pointer
  and the stack bounds) and aborts. Before, that switch blocked SIGSEGV
  through the garbage signal mask and then faulted, so the process died with
  only the shell's `Segmentation fault (core dumped)` and no `march: fatal`
  line, which is all one CI crash of `native_run_until_idle_ping_pong` left.

### Fixed

- **`HttpTransport.request` now sends HTTPS over verified TLS.** The convenience
  request APIs no longer reject `https://` URLs or risk sending them over a plain
  socket: they establish TLS with SNI and certificate verification, then issue the
  HTTP/1.1 request. The lower-level APIs that take a raw file descriptor still
  reject HTTPS, because a descriptor alone does not establish a TLS session.

- **Sending one actor's message to another actor's pid is a compile error when the
  types show it.** `send` didn't relate the message to the target, so
  `send(logger_pid, Increment(1))` compiled and the message was silently dropped at run
  time. When the pid's state type is a different record from the message's actor's
  state, it is now rejected (`send_wrong_actor`). Two actors whose state records have
  the same shape still can't be told apart, since a pid's type is its actor's state.
  The same error catches two actors sharing a handler name, where a bare name picks
  one of them and compiled and interpreted code used to disagree.
- **`forge test` no longer segfaults calling an interface impl through a generic
  helper.** Under `--test`, an `impl` method that read the clock, the console or any
  other mockable operation was compiled with a hidden capability parameter, but a
  call reaching it through the interface from generic code didn't pass one, so every
  argument shifted by one (#708). Such impls are now compiled without the hidden
  parameter; an operation inside one runs on the real capability rather than a
  `with_cap` mock.
- **A session that forms just as a peer node dies no longer outlives it.** For a
  moment after a node's connection closed, the cluster node still handed out that
  connection to sessions being set up. A session that linked to it in that window
  never heard that the node was gone and waited for that link's end for ever,
  so a SIGTERM drain on its node ran to its hard deadline and exited 1. A dead
  connection is now no longer handed out from the moment it closes.

- **`march --jit` names the program's own atoms.** `to_string(:zz)` printed
  `:<atom>` under `--jit` (both the ORC and clang backends) for any atom the stdlib
  does not itself use; it now prints `:zz`, as the interpreter and `--compile` do.

- **Security: `Uri.merge_strict` now rejects every path traversal above the root.**
  The guard was off by one: the empty segment before a path's leading `/` absorbed one
  `..`, so against a base path `/a/b/c` the reference `../../../etc/passwd` was accepted
  as `Ok(...)` with path `etc/passwd`, and only four `..` were rejected. Any `..` with
  nothing left to remove is now an `Err`, including one in an absolute-path reference
  (`/../etc/passwd`). If you used `merge_strict` to vet untrusted relative references,
  upgrade.
- **`Uri.merge` keeps the leading `/` (RFC 3986 §5.2.4).** Surplus `..` segments turned
  the path relative, so `../../../x` against `https://example.com/a/b/c` gave
  `"https://example.comx"`; it now gives `"https://example.com/x"`. Merging also follows
  §5.2 in the remaining cases: dot segments are removed from absolute-path and
  network-path references too, a base with an empty path merges as `/` + the reference,
  and a fragment-only reference keeps the base query.
- **`Uri.parse` reads relative references per RFC 3986 §4.2.** A scheme-less string not
  starting with `/` was split as `host/path` (`Uri.parse("../d")` had host `..`), and
  `//other.com/x` put everything in the path. Now only `//` introduces an authority:
  `../d` and `a/b` are paths, `//other.com/x` has host `other.com` and path `/x`, and
  `Uri.to_string` writes such a reference back with its `//`. A `://` inside a path or
  query (`/go?to=http://x`) no longer makes a scheme.
- **The in-browser REPL no longer runs out of stack.** On the playground, cookbook and
  "Try it" pages, `List.map` over more than about 200 elements, or a recursive function
  a few hundred calls deep, failed with "Maximum call stack size exceeded". The
  interpreter is now compiled so that recursion depth is limited by memory: a
  100,000-element list or 100,000-deep recursion works. Call-heavy code runs about a
  third slower, and the download is about 10% smaller. Also, defining a function after
  `main` no longer runs `main` again.

- **`march repl` no longer crashes on an atom inside a value.** `Err(:invalid)`,
  `Some(:a)`, `[:a, :b]`, `(:a, 1)` and `UUID.parse("not-a-uuid")` killed the REPL with a
  segmentation fault; they now print. A `None` inside a list or tuple prints as `None`
  instead of `null`. Compiled programs had a related bug: an `Option(Atom)` built from a
  literal atom (`Some(:a)`) did not match its own atom (`x == :a` was `false`) and printed
  as `Some(:<atom>)`. Both are fixed.

- **`march repl` prints negative numbers inside lists, options and tuples correctly.**
  The native REPL showed `[-1, 2]` as `[9223372036854775807, 2]` (and likewise
  `Some(-1)`, `(-1, 2)`, `NativeArray.to_list_i32(...)` with a negative element). Only
  the printed result was wrong; the values themselves, `--compile` and the interpreter
  were always right.

- **The in-browser REPL downloads a tenth as much, and the Tetris playground compiles
  again.** The REPL on the playground, cookbook and landing pages loaded a 19.7 MB
  development build (2.1 MB compressed); it is now a 1.9 MB release build (408 KB
  compressed). Editing the Tetris playground and pressing Run had failed on every
  program since at least July; it compiles and runs again. Both are now rebuilt
  automatically after every compiler or stdlib change, which also fixes `Json` in the
  REPL (`unbound variable: string_byte_at`).

- **A topology app under continuous session traffic stops on Ctrl-C/SIGTERM.**
  A node whose hook tasks kept starting sessions (an `initiate_<Role>` loop) never
  drained: each new session kept the count above zero, so every drain ran to its
  `[drain] hard_ms` (120 s by default) and exited 1, and under `forge run
  --processes` the pools after it then waited their own turn. A draining node now
  starts no new session (`initiate_<Role>` returns `Err(Left("draining"))`); a
  session whose initiating node died while it formed now gives up once the cluster
  declares that node dead instead of holding its slot for 30 s; and a second
  SIGTERM or SIGINT to a draining node stops it at once, as documented, instead of
  being ignored.
- **The release archives include the vendored C libraries, so a prebuilt
  `march` can compile programs again.** The v0.5.0 archives bundled
  `runtime/*.c` and `*.h` but not `runtime/third_party/` (BLAKE3 and mimalloc,
  vendored since 0.4.0), so every `march --compile` from a prebuilt toolchain
  failed with `'third_party/blake3/blake3.h' file not found`. The packaging now
  copies the directory, and the release build compiles and runs a program with
  each packaged archive before publishing. The v0.5.0 archives were rebuilt
  and replaced; reinstall with `forge toolchain install v0.5.0`.

### Documentation

- **Overstated claims on the landing page and in the docs are corrected.** The
  tree-transform benchmark showed numbers no recorded run produced (Rust 9977 ms,
  "19x faster than Rust"); it now shows the `bench/RESULTS.md` medians (March 579 ms,
  OCaml 3670, Rust 4902, Elixir 2369) and says the other languages allocate a fresh
  tree each pass. The README's FBIP table and its "7x faster than C" claim (no C
  program is benchmarked) are replaced the same way. The landing page no longer calls
  actors "typed" or says shared mutable state is a compile error, since `send` does not
  check a message against the target actor. The hot-reload page gains a "Current limitations" section listing the open issues,
  and the memory-model chapter describes the march-lean oracle instead of calling it
  "not started".
- **`Actor.call`'s timeout under the interpreter is described accurately.** The actors chapter said the timeout is real on both backends. Compiled, the caller stops waiting at `timeout_ms`; under the interpreter the handler runs to completion first and a late reply is then discarded and reported as `Err`, so a slow handler still blocks the caller for its full duration. The chapter now says so, in the call section and in the list of backend differences.

- **The stdlib API reference has syntax highlighting, and Http is documented.**
  Code examples on march-lang.org/docs/stdlib/ were plain monochrome text: the
  generator only coloured fences tagged with a language, and the pages shipped
  no highlight colours. Examples are now highlighted as March in both themes.
  The paragraphs after the first in many doc comments no longer render as code
  blocks, and the comment above a `type` now appears as its description. Every
  `Http` function and type has a description, and its examples are now run in CI.

[Unreleased]: https://github.com/march-language/march/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/march-language/march/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/march-language/march/releases/tag/v0.1.1
