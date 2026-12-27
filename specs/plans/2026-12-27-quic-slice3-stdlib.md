# QUIC slice 3: `Quic` in the stdlib. Implementation plan

**Goal:** a March program can listen, connect, and use streams over QUIC. A program that does not
use `Quic` links exactly what it did before.

**Spec:** `2026-12-22-quic-layer-plan.md` (D1's rules, D3, "March API", "Where it builds").
**Builds on:** the engine, `2026-12-23-quic-slice2-engine.md`.

## The pieces

| File | What it does |
|---|---|
| `runtime/march_quic.c` | sockets, the driver, locks, waiters, handle releases, the `quic_*` builtins |
| `runtime/march_quic_engine.c` | six small additions (below) |
| `stdlib/quic.march` | the API over the builtins; capability checks |
| `bin/stage_backend.ml` | OpenSSL 3.5 probe, the compile error, the QUIC objects |

**One driver per endpoint.** A daemon green thread owns the socket: it receives a batch, feeds the
engine, runs what is due, then sleeps until a datagram, the next deadline, or a poke. A client's
`connect` makes its own endpoint, socket and driver. That costs a descriptor per client connection
and is simple; sharing can come later without an API change.

**Any thread sends.** A `write` hands data to the engine under the connection's lock, builds up to 16
datagrams, releases the lock, and sends them. A flag lets one thread at a time send for a
connection, so datagrams stay in order.

## Locks

Taken in this order, never held across a park, a system call, or a March allocation:

1. a connection's lock (`cfg.conn_lock`);
2. the endpoint's lock: accept queue, waiters, the list of connections the driver must look at;
3. the engine's own (`cfg.lock`).

The driver never takes a connection's lock while it holds the endpoint's.

**No lost wakeup, no lost deadline.** A waiter registers under the lock that guards its condition.
A driver about to sleep publishes until when, then checks the deadline and its list again; a thread
that brings a deadline forward reads what was published, and pokes the driver if it is later.

## When things end

March frees a value after its last use, so handles are often dropped early. A server that accepts a
stream and never looks at the `Connection` again must keep the connection.

| Event | Result |
|---|---|
| `Quic.close(conn, code, reason)` | at once; unsent data is lost; every task parked on it wakes with `Closed` |
| The `Connection` and all its stream handles are dropped | closes with code 0 when every stream is over (finished data acknowledged), after 30 s at most |
| An unfinished `SendStream` is dropped | reset with code 0 |
| An unread `RecvStream` is dropped | STOP_SENDING with code 0 |
| The peer closes | a stream it had finished can still be read to its end; everything else is `PeerClosed` |
| `Quic.close_endpoint(ep, drain_ms)` | refuses new connections, waits up to `drain_ms` for the open ones, closes the rest; the port is free when it returns |
| An `Endpoint` is dropped | refuses new connections; the open ones go on |

This differs from the design's "a `Connection` closes with code 0" when dropped. The row about the
peer closing is new too: without it, a reader slower than the network would lose the end of a reply
from a peer that finished and left.

## Engine additions

`mq_stream_set_user` and `mq_event_t.user` (events find their waiters without a second table);
`mq_conn_streams`; `mq_endpoint_refuse`; `mq_conn_stats`; finished streams stay readable after the
connection ends, unless we closed it.

## Compiler side

- New role `quic` in `runtime/sources.list`: `march_quic.c`, `march_quic_engine.c`. They and ngtcp2
  are compiled only for a program that calls a `march_quic_*` symbol, by a second call to
  `Runtime_archive.ensure` with its own flags, into their own archive.
- Such a program without OpenSSL 3.5 or later (3.x), or for a cross target, is a compile error that
  names the version found and the version needed.
- `MARCH_OPENSSL_PREFIX=DIR` names the OpenSSL to build against, for a host whose own is too old.
  It is part of the cache key.
- The REPL's runtime library gets `march_quic.c` without `-DMARCH_QUIC`, which makes it a stub that
  says no. The interpreter says that QUIC needs a compiled program.

## Capabilities

`listen` checks `IO.NetListen` on the port. `connect` checks `IO.NetConnect.TLS` on `host:port`.
Using a handle needs none.

## Tasks

- [x] 1. Engine additions, each with a case in `test/test_quic_engine.c`.
- [x] 2. `march_quic.c`; handle kinds 10 to 13.
- [x] 3. Driver and link: probe, error, role, archive, stub, `--static`, cache key.
- [x] 4. Builtin tables and `stdlib/quic.march`.
- [x] 5. Tests: errors and closing (each handle wakes whoever is parked on it), 1,000 connections of
      10 streams, TSAN, aioquic both ways, link unchanged without QUIC.
- [x] 6. Docs, CI, changelog, progress note. One fresh review, one fix pass.

## Review focus

1. The driver frees an engine connection while another thread is between two sends for it.
2. A handle is released by a destructor on a thread that is not a green thread.
3. A connection dies in the accept queue.
4. `close_endpoint` while tasks are parked in `accept`, `accept_bi`, `read` and `write`.
5. A write that parks on a full buffer when the peer stops the stream, resets, or vanishes.
