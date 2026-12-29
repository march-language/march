# HTTP/3 on several threads, and larger batches for the kernel

Slice 4 of `specs/plans/2026-12-22-quic-layer-plan.md`.

- **Shards** (`runtime/march_h3_host.c`). On Linux HTTP/3 has as many event-loop threads as TCP has, up to 8. Each
  has a UDP socket on the same port (`SO_REUSEPORT`), a QUIC endpoint and the connections the kernel sends it.
  macOS does not spread UDP over such sockets, so it has one.
- **Connection IDs name their shard** (D5 of the plan). An ID's first byte is the shard XOR a keyed hash of the other
  15, so an ID tells an observer nothing. A client that changes its address may reach another thread, which passes
  its packets on to the owner's inbox. Only short packets with an ID the thread does not know are passed on, and at
  most 1024 wait; more are lost, like any datagram.
- **GSO and GRO** (`runtime/march_quic_sock.c`), for HTTP/3 and `Quic`. Datagrams of one length to one address go to
  the kernel as one message, and arrive as one. If the kernel refuses a run, its datagrams are sent one by one; after
  `EIO` (a device that cannot do it) the socket stops trying.
- The limits on connections, handshakes and buffers are the server's, so each shard has a part of them. Buffers are at
  least 64 MiB per shard, so on many threads their sum can be above the old limit.
- A port that another process has is still an error: the server first binds it alone. After that, another process of
  the same user could join it, as for the TCP listeners.

**A bug the new test found:** a client that changed its address twice in quick succession could lose its connection. We
accepted only 2 of a client's connection IDs at a time, and each move needs a new one. With none left ngtcp2 drops the
client's packets, those that bring new IDs among them. We now accept 8, all that ngtcp2 has room for.

**A bug that macOS CI found with the new socket test:** since `march_quic_sock.c` was split off (2026-12-28), a program
that uses `Quic` or `http3()` did not compile on macOS (`IPV6_PKTINFO` needs `__APPLE_USE_RFC_3542`). The socket test
runs there, and now also compiles `march_quic.c` and `march_h3_host.c`, so that this shows at once.

Changing address once already worked with one thread. The shards had to keep that.

## Measurements

`bench/http3/run.sh`, loopback, Linux x86-64, a virtual machine with 4 CPUs: 2 for the server at most, 2 for the
client. Medians.

| | Before | After, 1 server CPU | After, 2 server CPUs |
|---|---|---|---|
| Download, 4 MB bodies | 3.65 Gbit/s, 2.36 CPU s/GiB | 6.63, 1.29 | 11.75, 1.45 |
| Upload | 4.3 Gbit/s, 1.98 CPU s/GiB | 6.68, 1.23 | 10.70, 1.39 |
| Small requests | 242k/s | 265k/s | 474k/s |

- The one-CPU columns are 5 runs of 1 s with 4 connections, the two versions taking turns; small requests vary by
  about 20% between runs, so their difference there is not a result. The two-CPU column is 3 runs of 2 s with 8
  connections. In the same runs the old server, which could use only one CPU, had 3.90, 4.19 and 265k.
- Batches of 64 datagrams instead of 16: downloads 6.63 instead of 5.84 Gbit/s, uploads the same.
- **Finer deadlines: not adopted.** With the loop's waits in nanoseconds (`epoll_pwait2`) instead of 1 ms steps,
  4 MB downloads got 980 instead of 964 Mbit/s at 22 ms round trip, and the same 137 at 105 ms.

## Tests

- `scripts/quic-tls-test.sh --sock` (`test/test_quic_sock.c`): runs over real sockets, and kernel refusals injected.
- `shards`, `shard_guess` and `shard_hidden` in `test/test_quic_engine.c`: every ID a client gets leads to its owner,
  guessed IDs never name a shard that does not exist, and first bytes look random.
- `scripts/http3-test.sh`: four clients that change address and connection ID during downloads, on four threads; and
  a port that is taken.

Not tried: a server on macOS (its sockets are tested in CI), `--static`, IPv6 (this machine has none; the socket test tries it where there is one), a real
network.
