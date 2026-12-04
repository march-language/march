# A post-quantum-only TLS group list is enforced (2026-12-03, issue #1400)

## Symptom

`Tls.set_groups(ctx, ["X25519MLKEM768"])` is documented as the way to require
post-quantum key exchange, but a peer limited to TLS 1.2 with an RSA
key-exchange cipher still completed a handshake with such a context, on both
the client and the server side. `Tls.negotiated_group` then said `None` and
`Tls.is_post_quantum` false, but nothing refused the connection.

## Cause

`march_tls_ctx_set_groups` (`runtime/march_tls.c`) only called
`SSL_CTX_set1_groups_list`. The context's minimum version stayed TLS 1.2
(`ctx_set_min_version`), and TLS 1.2 RSA key transport and finite-field DHE
never consult the group list. `march_tls_connect` / `march_tls_accept` returned
the connection as soon as `tls_drive` finished, without looking at the group.

## Fix

The rule: a list is post-quantum-only when every group it adds has `MLKEM` in
its name, any case (`X25519MLKEM768`, `SecP256r1MLKEM768`, `MLKEM768`, ...).
`:` and the OpenSSL 3.5 tuple `/` separate entries, the `?` and `*` prefixes
are skipped, a `-` entry adds nothing, and anything else (`DEFAULT`, a
classical group) makes the list not post-quantum-only. The same `MLKEM` test
is what `Tls.is_post_quantum` already used.

Such a list marks the context PQ-required (an `SSL_CTX` ex_data slot holding
the previous minimum version + 1, no allocation):

1. the minimum protocol version is raised to TLS 1.3, so a TLS 1.2-only peer
   fails in the handshake (protocol-version alert);
2. after each successful handshake, `march_tls_connect` and
   `march_tls_accept` read the negotiated group once
   (`pq_required_violation`) and, if it is not an ML-KEM group, send
   close_notify, free the session and return `Err` ("post-quantum key exchange
   required, but the handshake did not negotiate an ML-KEM group"). Contexts
   that are not PQ-required pay one ex_data lookup per handshake.

A later `set_groups` with a non-PQ-only list clears the mark and restores the
previous minimum version.

Other runtimes: the interpreter's TLS builtins are stubs with no handshake
(nothing to enforce; the doc says so), and the JS target rejects every TLS
builtin at compile time. The HTTPS server (`march_tls_server.c`,
`march_tls_session.c`) builds its contexts with the fixed default list and has
no `set_groups`, so it is not affected.

## Tests

`test/test_tls_groups.ml`, `test_pq_required` (suite `stdlib`, group
`tls_groups`, `Slow`): an `openssl s_server -tls1_2 -cipher kRSA` peer and an
`openssl s_client -tls1_2 -cipher kRSA` against the probe's March server.

- P0 (control): a default client context completes TLS 1.2 RSA with that peer.
- P1: a client restricted to `["X25519MLKEM768"]` refuses it.
- The server restricted the same way refuses the TLS 1.2 RSA `s_client`.
- P2 (control): restricted client and restricted server agree on
  X25519MLKEM768 on both ends.

Without the fix P1 and the server-side check fail (P1 completes with
`group=none`, the server accepts the `s_client` with `group=none`). With the
TLS 1.3 floor disabled and only the post-handshake check left, both refusals
still happen, with the check's own message, so each layer works alone.

The RSA peer must be real OpenSSL: LibreSSL's `s_server` (macOS `/usr/bin`)
does not serve this configuration, so the test looks for an `OpenSSL` CLI on
PATH, then Homebrew's `openssl@3`. Without one, or with a linked OpenSSL that
has no ML-KEM (where `set_groups` itself must be the Err), it says so and
asserts what it can.
