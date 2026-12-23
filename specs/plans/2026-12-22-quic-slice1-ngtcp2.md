# QUIC slice 1: vendor ngtcp2 and prove it

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Bring ngtcp2 into March's tree and decide, on evidence, whether its experimental OpenSSL backend is good enough to build on.

**Architecture:** The upstream sources are copied unmodified under `runtime/third_party/ngtcp2`. A C test puts a client and a server in one process, joined by a simulated link with a fake clock and seeded loss, so every failure replays from its seed. The compiler, the runtime and the stdlib are not touched.

**Tech stack:** C (gnu11), ngtcp2 1.27.0, OpenSSL 3.5 or later, dune, GitHub Actions.

**Spec:** `specs/plans/2026-12-22-quic-layer-plan.md`, decisions D1 and D2 and slice 1.

## Global constraints

- ngtcp2 is v1.27.0, commit `7e02290f4b90f7986eb7ff298e90e0cd30e10403`, unmodified.
- OpenSSL must be 3.5.0 or later and major version 3.
- A host without it skips the test and says so; it never fails there. `QUIC_REQUIRE=1` turns the skip into a failure.
- No change to `bin/`, `lib/`, `stdlib/`, `runtime/*.c`, `runtime/*.h` or `runtime/sources.list`.
- No real clock and no real socket in the test. Time is an input.
- Assertions stay on (`NDEBUG` unset), as in the runtime.
- March worktree rules: pass `--root .` to dune, and never use `eval $(opam env)`.

## Review focus

1. **An empty UDP datagram arrives.** It is ignored. ngtcp2 asserts on it. (Task 2, `empty_datagram`)
2. **The network duplicates packets.** Data still arrives once and intact. (Task 2, `duplicates`)
3. **The peer vanishes during the handshake.** The client gives up at its idle timeout and does not retransmit forever. (Task 2, `peer_vanishes`)
4. **The client does not trust the certificate.** Both ends fail, and the server learns why. (Task 2, `untrusted_cert`)
5. **The host has an old OpenSSL, or version 4 first in pkg-config.** The runner picks the right one or skips with the version it found. (Task 1, step 6)

## Files

| File | Purpose |
|---|---|
| `runtime/third_party/ngtcp2/` | Upstream sources, `COPYING`, our `config.h`, generated `version.h`, `UPSTREAM.md` |
| `scripts/vendor-ngtcp2.sh` | Fetches a release, checks it, copies the file set. Used now and for each update |
| `scripts/quic-tls-test.sh` | Finds OpenSSL, builds the test, runs it. dune, CI and people all use this |
| `test/quic_sim.h`, `test/quic_sim.c` | Endpoints, fake clock, lossy link |
| `test/test_quic_tls.c` | The cases |
| `test/dune`, `.github/workflows/ci.yml`, `.github/workflows/README.md`, `scripts/affected.sh` | Wiring |

---

### Task 1: ngtcp2 in the tree, with a handshake and a transfer

**Files:**
- Create: `scripts/vendor-ngtcp2.sh`, `runtime/third_party/ngtcp2/**`, `scripts/quic-tls-test.sh`, `test/quic_sim.h`, `test/quic_sim.c`, `test/test_quic_tls.c`
- Modify: `test/dune` (after the `test_tls_server_runner` rules)

**Interfaces (produced, used by Task 2):**

```c
/* test/quic_sim.h */
typedef struct {
  ngtcp2_conn *conn;                 /* NULL until the server accepts */
  SSL *ssl; ngtcp2_crypto_ossl_ctx *octx; ngtcp2_crypto_conn_ref ref;
  int is_server, hs_done, fin;       /* handshake done; peer's FIN seen */
  int err;                           /* first ngtcp2 error, 0 if none */
  uint64_t peer_code;                /* error code in the peer's CONNECTION_CLOSE */
  uint64_t rx_bytes; int key_updates;
} qs_ep;

typedef struct {
  uint64_t seed;
  int loss_pct, dup_pct;             /* applied to each datagram, both ways */
  int drop_from_server;              /* 1: nothing the server sends arrives */
  size_t send_bytes;                 /* client to server on one stream, then FIN; 0: handshake only */
  int update_key;                    /* client starts a key update after a third of the data */
  long max_events;                   /* stop here; -1: no limit */
  const char *alpn;                  /* NULL: "march" */
  SSL_SESSION *resume;
} qs_opts;

typedef struct { int done; uint64_t elapsed_ms; long datagrams, server_retries; } qs_result;

SSL_CTX *qs_server_ctx(int extra_names, const char *groups);   /* fresh P-256 self-signed "localhost" */
SSL_CTX *qs_client_ctx(int verify_peer);
qs_result qs_run(qs_ep *client, qs_ep *server, SSL_CTX *cctx, SSL_CTX *sctx, const qs_opts *o);
int  qs_server_datagram(qs_ep *server, SSL_CTX *sctx, const uint8_t *p, size_t n);  /* 0: used, -1: ignored */
void qs_ep_free(qs_ep *e);
```

`done` is 1 when the server has seen FIN with every byte correct, or, with `send_bytes == 0`, when both handshakes are complete.

- [ ] **Step 1: Write `scripts/vendor-ngtcp2.sh VERSION SHA256`**

  It downloads `ngtcp2-VERSION.tar.xz` from the GitHub release into a new temporary directory, stops unless the SHA-256 matches the argument, and replaces the copied files under `runtime/third_party/ngtcp2`. `config.h` and `UPSTREAM.md` are ours and are left alone.

  Files copied:
  - `COPYING`
  - `lib/*.c`, `lib/*.h`, `lib/includes/ngtcp2/ngtcp2.h`
  - `crypto/shared.c`, `crypto/shared.h`, `crypto/ossl/ossl.c`
  - `crypto/includes/ngtcp2/ngtcp2_crypto.h`, `crypto/includes/ngtcp2/ngtcp2_crypto_ossl.h`

  It writes `lib/includes/ngtcp2/version.h` with the version string and number (1.27.0 is `0x011b00`).

- [ ] **Step 2: Vendor 1.27.0**

  Take the SHA-256 from the release's `checksums.txt` and record it in `UPSTREAM.md`.

  Run: `ls runtime/third_party/ngtcp2/lib/*.c | wc -l`
  Expected: `46`, the number of sources in upstream's `lib/CMakeLists.txt`.

- [ ] **Step 3: Write `config.h` and `UPSTREAM.md`**

  `config.h` replaces upstream's configure step:

  | Macro | Linux | macOS |
  |---|---|---|
  | `HAVE_ARPA_INET_H`, `HAVE_NETINET_IN_H`, `HAVE_NETINET_IP_H`, `HAVE_UNISTD_H` | 1 | 1 |
  | `HAVE_ENDIAN_H`, `HAVE_BYTESWAP_H`, `HAVE_ASM_TYPES_H`, `HAVE_LINUX_NETLINK_H`, `HAVE_LINUX_RTNETLINK_H` | 1 | unset |
  | `HAVE_DECL_BE64TOH`, `HAVE_DECL_BSWAP_64` | 1 | 0 |
  | `HAVE_EXPLICIT_BZERO` | 1 | unset |
  | `HAVE_MEMSET_S` | unset | 1 |

  `WORDS_BIGENDIAN` and `DEBUGBUILD` stay unset: March has no big-endian target.
  `UPSTREAM.md` follows `runtime/third_party/mlkem-native/UPSTREAM.md`: source, tag, commit, tarball SHA-256, copied files, local modifications (none), how to update.

- [ ] **Step 4: Write the first two cases in `test/test_quic_tls.c`**

  The runner prints one line per case, `ok NAME` or `FAIL NAME seed=N err=...`, and exits 1 if any failed. `--seeds N` sets the seeds per case (default 200); `--only NAME --seed N` replays one.

```c
static int case_handshake(uint64_t seed) {
  qs_opts o = { .seed = seed, .max_events = -1 };
  /* run, then: */
  CHECK(r.done && client.hs_done && server.hs_done);
  CHECK(alpn_is(client.ssl, "march") && alpn_is(server.ssl, "march"));
  CHECK(strcmp(SSL_get0_group_name(client.ssl), "X25519MLKEM768") == 0);
}

static int case_transfer(uint64_t seed) {
  qs_opts o = { .seed = seed, .send_bytes = 1 << 20, .max_events = -1 };
  CHECK(r.done && server.fin && server.rx_bytes == (1 << 20));
}
```

- [ ] **Step 5: Implement `quic_sim.c`**

  Decisions the tests do not settle:
  - One-way delay is 10 ms, plus 0 to 7 ms of seeded jitter when `loss_pct > 0`.
  - The clock jumps to the next arrival or `ngtcp2_conn_get_expiry`. It never reads the system clock.
  - Byte `i` of the stream is `(uint8_t)(i * 31)`, checked on arrival. Send from one static buffer: ngtcp2 needs the bytes unchanged until they are acknowledged.
  - Transport parameters: 1 MiB per connection, 256 KiB per stream, 60 s idle timeout.
  - Server groups default to `X25519MLKEM768:X25519:P-256`; the client always offers those three.
  - On `NGTCP2_ERR_RETRY` or `NGTCP2_ERR_DROP_CONN` from the server's `ngtcp2_conn_read_pkt`, free the server end, count it in `server_retries`, and carry on.
  - On any other error, send `ngtcp2_conn_write_connection_close` built from the TLS alert or the library error.
  - `qs_ep_free` runs, in order: `SSL_set_app_data(ssl, NULL)`, `SSL_set_shutdown(ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN)`, `ngtcp2_conn_del`, `ngtcp2_crypto_ossl_ctx_del`, `SSL_free`.

- [ ] **Step 6: Write `scripts/quic-tls-test.sh [--sanitize] [--runtime-flags] [-- TEST ARGS]`**

  Finding OpenSSL: `$QUIC_OPENSSL_PREFIX` if set, then `/opt/homebrew/opt/openssl@3`, `/usr/local/opt/openssl@3`, then `pkg-config openssl`. The version comes from `OPENSSL_VERSION_STR` in that installation's own `opensslv.h`. If it is missing, below 3.5 or not major version 3, print `SKIP quic-tls: OpenSSL VERSION found, 3.5 or later (3.x) needed` and exit 0, or exit 1 under `QUIC_REQUIRE=1`.

  Print the OpenSSL version and compiler as the first line. Compiler: `$CC`, else `cc`. Under `--sanitize` on macOS, use Homebrew's LLVM clang if it is installed. On this machine (macOS with Apple clang) even an empty ASAN program hangs.

  Flags for every file: `-std=gnu11 -g -fno-strict-aliasing -fwrapv -DHAVE_CONFIG_H -DNGTCP2_STATICLIB`, with the include paths `.`, `lib/includes`, `lib`, `crypto/includes` and `crypto` of the vendored tree. Add `-DBUILDING_NGTCP2` for `lib/*.c`. Use `-Wall -Wextra` only for our three test files. Compile the objects in parallel.

  `--sanitize` adds `-fsanitize=address,undefined -fno-sanitize-recover=undefined` to ngtcp2 as well as the test. `--runtime-flags` adds `-Dfree=march_free_any -Drealloc=march_realloc_any`, as `march --compile` does, and links a two-function shim compiled without them.

  Check the probe: `QUIC_OPENSSL_PREFIX=/nonexistent scripts/quic-tls-test.sh` prints the SKIP line and exits 0; with `QUIC_REQUIRE=1` it exits 1.

- [ ] **Step 7: Add the dune rule**

  Alias `runtest-quic-tls`, included in `runtest`. Its deps are the script, the three test files and `(source_tree ../runtime/third_party/ngtcp2)`.

- [ ] **Step 8: Run it**

  Run: `scripts/quic-tls-test.sh`, then `scripts/quic-tls-test.sh --sanitize`, then `scripts/quic-tls-test.sh --runtime-flags`
  Expected each time: `ok handshake`, `ok transfer`, exit 0.

  Run: `dune build --root . @test/runtest-quic-tls && scripts/check-runtime-sources.sh`
  Expected: both pass.

- [ ] **Step 9: Commit**

```bash
git add scripts/vendor-ngtcp2.sh scripts/quic-tls-test.sh runtime/third_party/ngtcp2 test/quic_sim.h test/quic_sim.c test/test_quic_tls.c test/dune
git commit -m "Vendor ngtcp2 1.27.0 and test a QUIC handshake over OpenSSL"
```

---

### Task 2: The cases that decide go or no-go

These aim at what upstream's README calls out in the OpenSSL backend: it must keep handshake data and transport parameters alive until OpenSSL is finished with them. Loss, long flights, retries and early frees are what would break that.

**Files:**
- Modify: `test/test_quic_tls.c`, and `test/quic_sim.c` if a case exposes a gap

**Interfaces:** consumes everything in Task 1's `quic_sim.h`; produces nothing new.

- [ ] **Step 1: Write the seeded cases**

  Each runs once per seed and requires `r.done`:

  | Case | Options | Also check |
  |---|---|---|
  | `loss_transfer` | 10% loss, 256 KiB | `rx_bytes == 262144` |
  | `loss_handshake` | 30% loss, no data | both `hs_done` |
  | `big_certificate` | 10% loss, 1,000 bytes, `qs_server_ctx(300, NULL)` | |
  | `hello_retry` | 10% loss, 1,000 bytes, server groups `"P-256"` | `SSL_get0_group_name` answers `secp256r1` |
  | `key_update` | 5% loss, 256 KiB, `update_key = 1` | `key_updates > 1` on the server |
  | `duplicates` | 20% duplicated, 5% loss, 128 KiB | `rx_bytes == 131072` |

- [ ] **Step 2: Write the cases that end early**

```c
/* abandoned: for each seed, 5 runs with 10% loss, alternating the big-certificate and
   P-256-only servers, max_events = (seed * 5 + i) % 60, then free both ends.
   The assertion is that no sanitizer, assertion or leak report appears. */

static int case_resumption(void) {        /* no loss */
  /* connection 1: 64 KiB, keep the last ticket; free both ends; connection 2 resumes */
  CHECK(!SSL_session_reused(first_client.ssl));
  CHECK(r2.done && SSL_session_reused(client.ssl) && SSL_session_reused(server.ssl));
}

static int case_alpn_mismatch(void) {     /* .alpn = "other" */
  CHECK(!r.done && server.err == NGTCP2_ERR_CRYPTO);
  CHECK(client.peer_code == (NGTCP2_CRYPTO_ERROR | 120));   /* no_application_protocol */
}

static int case_untrusted_cert(void) {    /* qs_client_ctx(1) */
  CHECK(!client.hs_done && !server.hs_done && client.err == NGTCP2_ERR_CRYPTO);
  CHECK(server.peer_code == (NGTCP2_CRYPTO_ERROR | 48));    /* unknown_ca */
}

static int case_peer_vanishes(void) {     /* .drop_from_server = 1 */
  CHECK(!r.done && client.err == NGTCP2_ERR_IDLE_CLOSE);
  CHECK(r.elapsed_ms == 60000 && r.datagrams < 100);
}
```

- [ ] **Step 3: Write the hostile first datagrams**

```c
static int case_empty_datagram(void) {
  CHECK(qs_server_datagram(&server, sctx, buf, 0) == -1 && server.conn == NULL);
}
/* garbage: 200,000 random datagrams of 1 to 1,499 bytes from one seed; every second one
   gets a QUIC v1 long header (first byte |= 0xc0, version 00 00 00 01). Each goes to a
   fresh server end through qs_server_datagram, which is then freed.
   The assertion is that hs_done stays 0 and nothing is reported. */
```

- [ ] **Step 4: Run them**

  Run: `scripts/quic-tls-test.sh --sanitize -- --seeds 200`
  Expected: 15 lines starting `ok`, exit 0.

  If one fails, first replay its seed and decide whether `quic_sim.c` is at fault. In the spike, both early failures were harness mistakes: a reused send buffer and an unhandled `NGTCP2_ERR_RETRY`.

- [ ] **Step 5: Prove the tests can fail**

  Make each change, confirm the named case fails, and undo it:
  - Remove the `SSL_set_shutdown` call: `resumption` fails.
  - Remove the zero-length check in `qs_server_datagram`: `empty_datagram` aborts.
  - Send from a stack buffer reused for each packet: `loss_transfer` fails.

- [ ] **Step 6: Check for leaks on macOS**

  Run: `leaks --atExit -- BINARY --seeds 5` on the unsanitized binary. Linux gets this from LeakSanitizer in Task 3.
  Expected: `0 leaks for 0 total leaked bytes`.

- [ ] **Step 7: Commit**

```bash
git add test/test_quic_tls.c test/quic_sim.c test/quic_sim.h
git commit -m "Test ngtcp2's OpenSSL backend under loss, retries, resumption and early frees"
```

---

### Task 3: Linux CI and the decision

**Files:**
- Modify: `.github/workflows/ci.yml` (beside `h2spec-gate`), `.github/workflows/README.md`, `scripts/affected.sh` (before the `runtime/*` rule), `specs/plans/2026-12-22-quic-layer-plan.md`
- Create: `specs/progress/2026-12-22-quic-ngtcp2-vendored.md` (use the landing date)

- [ ] **Step 1: Add the CI job**

  `quic-tls` on `ubuntu-26.04`, 10 minutes, no March toolchain. It runs only when the change touches `runtime/third_party/ngtcp2/`, `test/quic_sim.*`, `test/test_quic_tls.c` or `scripts/quic-tls-test.sh`. Give `h2spec-gate` a second output for this rather than adding another gate job, since runner slots are scarce.

  Its steps, both with `QUIC_REQUIRE=1`:
  - `scripts/quic-tls-test.sh --sanitize -- --seeds 2000`
  - `scripts/quic-tls-test.sh --runtime-flags -- --seeds 200`

  Finish with the same `first-failure` step as the `h2spec` job. The macOS job already runs the unsanitized test through `runtest`; the Ubuntu 24.04 test jobs print the SKIP line.

- [ ] **Step 2: Teach `scripts/affected.sh` the new files**

  They select `@test/runtest-quic-tls` and not the runtime suites, because nothing links ngtcp2 yet. Slice 3 changes that.

  Run: `scripts/affected.sh --files runtime/third_party/ngtcp2/lib/ngtcp2_conn.c`
  Expected: it names `@test/runtest-quic-tls` and no `codegen` suite.

- [ ] **Step 3: Run the job on a pull request that is not a draft and read its log**

  Expected: 15 `ok` lines from each step on Linux, no LeakSanitizer report, and the first line naming OpenSSL 3.5.x.

- [ ] **Step 4: Decide, and write it down**

  | Result | Decision |
  |---|---|
  | Every case green on macOS arm64 and Linux x86-64 | **Go.** D2 stands; start slice 2 |
  | A failure traced to `crypto/ossl` or OpenSSL, with an upstream fix released or a local patch under about 50 lines | **Go**, with the patch listed in `UPSTREAM.md` and reported upstream |
  | A failure there without such a fix | **No-go.** Repeat Tasks 1 and 2 with ngtcp2's picotls backend |

  Record the result, versions and seed counts under D2 in the design, and in the progress entry. The todo stays open until slices 1 to 6 land. No changelog entry: users see nothing yet.

- [ ] **Step 5: Run the doc checks and commit**

  Run: `scripts/check-docs.sh && scripts/check-runtime-sources.sh`
  Expected: both pass.

```bash
git add .github/workflows/ci.yml .github/workflows/README.md scripts/affected.sh specs
git commit -m "Run the QUIC TLS test on Linux and record the ngtcp2 decision"
```

## Not in this slice

The compiler's OpenSSL probe and compile error, linking ngtcp2 into March programs, and the `Quic` module (slice 3); the engine, Retry, limits and fuzzing (slice 2); nghttp3 (slice 6); interoperability with another QUIC implementation (slice 3).
