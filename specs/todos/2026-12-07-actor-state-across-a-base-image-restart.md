`[P2]` Keep actor state across a base-image restart (2026-12-07)

A restart (a new base image: toolchain, stdlib, runtime, `main`, compaction) loses every actor's
in-memory state. Hot deploys keep it; restarts cannot. Together with
`2026-12-07-zero-downtime-restart-for-one-host-pools.md` this is what stops "no deploy takes the
service down" from being true.

Questions for a plan: a snapshot of actor state through the existing `migrate_state` machinery
written before the drain and restored by the new base; what is not snapshottable (closures,
Vault handles, sockets); versioning the snapshot against the new image's schemas.
