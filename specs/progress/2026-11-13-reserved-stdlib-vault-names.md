`[P3]` Stdlib cluster tables can be opened by name from user code (2026-11-13)

Found by the ocap phase 2b final review (`.superpowers/sdd/2026-11-10-ocap-p2-handles-plan/final-review.md`,
"Pre-existing, not filed by this branch"). The cluster plumbing keeps state in named Vaults:
`node_queue_sinks : Vault(Bytes -> Unit)` (stdlib/node_queue.march, the closures a local
queue writes frames through), `net_kernel_mac_hooks` and `net_kernel_raw`
(stdlib/net_kernel.march). `Vault.open(name)` / `Vault.whereis(name)` accept any string
and let the caller pick the element type, so any `IO.Mut` holder can open these tables,
read or replace what is in them, and steer cluster writes. The threat model files this
under "Handles minted from a name" as a type-safety gap; for these tables it is an
authority gap too.

Expected: names the stdlib reserves (a `__march_` prefix, or a registry of reserved
names) cannot be opened from user code (an `Authority.check`-style refusal, or a
compile-time gate like `@[stdlib_internal]` on a name literal), and the stdlib's own
tables move under the reserved prefix.

Predates ocap phase 2b; not fixed there.

## Resolved (2026-12-10)

Every Vault table the standard library opens by name now lives under `__march.`
(`stdlib/{cluster_conn,cluster_node,control,net_kernel,node,node_queue,node_send,session,
session_node,topology}.march`), opened through new `@[stdlib_internal]` entry points
`Vault.reserved_new`, `reserved_open` and `reserved_whereis`. `Vault.acquire` (and `ns_drop`)
refuses a `__march.` name on every other path with
`CapError("IO.Mut", name, ByVaultType, "the name is reserved for the standard library")`. The
check is on the name, before mock namespacing, since nothing at run time tells stdlib code from
user code; `ByVaultType` is reused so no user's exhaustive match on `CapLimit` breaks.

`lib/ast/vault_dispatch.ml` rewrites the `reserved_*` calls to `reserved_typed_open` /
`reserved_typed_whereis` with the element-type stamp, as it does `new` / `open` / `whereis`
(without the stamp a mode-1 open is refused: "the Vault element type must be known").

A literal `__march.` first argument to a Vault or `Config.new_store` call in user code is the
compile-time error `cap_reserved_name` (`check_name_scopes`, `lib/typecheck/typecheck_caps.ml`;
explain page `specs/lang/errors/cap_reserved_name.md`).

`test/two_node/cluster_stop_loopback` read the sinks table directly; it now calls the new public
`NodeQueue.local_sinks()`. `test/two_node/cluster_ap_offer_retire` did the same with the offer
tables; it calls the new `SessionNode.offer_keys()`, and now also checks the count is above zero
while an offer is open.

Not moved: the control-plane tables the `control` desugaring generates into the user's own
module (`ctl_leader`, `ctl_locks`, …, `lib/desugar/control_wiring.march`). They are the app's
own tables, written in its module, not the standard library's.

Tests: `test/cap_conformance/vault_reserved_name.march` (open, new, whereis,
`Config.new_store`, `ns_set`, `ns_drop` refused; an ordinary name opens), test_compiler
"vault_reserved_literal_rejected", `test/errors/cap_reserved_name_1`.
