# Changelog

All notable changes to March are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.0.0/); versions follow
[Semantic Versioning](https://semver.org/).

This file starts at the point March adopted a changelog (2026-07-21).
Implementer-level detail on every change (including everything that shipped
before this file existed) lives in `specs/progress/` and `specs/todos/`;
git log is authoritative for exact commits.

**Past releases.** Older releases live in one file each under [`changelog/`](changelog/):

- [0.8.1](changelog/0.8.1.md) - 2026-12-01
- [0.8.0](changelog/0.8.0.md) - 2026-11-29
- [0.7.0](changelog/0.7.0.md) - 2026-11-02
- [0.6.0](changelog/0.6.0.md) - 2026-10-17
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

[Unreleased]: https://github.com/march-language/march/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/march-language/march/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/march-language/march/releases/tag/v0.1.1
