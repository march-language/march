`[P2]` Zero-downtime restart for a pool with one host (2026-12-07)

A restart keeps a service up only when the pool has two or more hosts and the deploy rolls
(`docs/hot-code-reload.md` "What still needs a restart"). A one-host pool has downtime on every
restart-class deploy (a base-image change, `main` or a hook, compaction). Not investigated.

Questions for a plan: hand the listener to a second process (socket passing / SO_REUSEPORT
overlap) while the old node drains; what the health gate means with one host; what happens to
actor state (see `2026-12-07-actor-state-across-a-base-image-restart.md`).
