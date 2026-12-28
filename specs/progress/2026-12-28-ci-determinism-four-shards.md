# CI: the full determinism corpus runs as four shards

Logged 2026-12-28.

`determinism (1)` and `determinism (2)` run `scripts/determinism-oracle.sh --corpus all`
on every push to `main`. The corpus grew from 498 programs (when it was split in two) to
about 1260. On 2026-12-23 the two shards took 57 and 58 of the step's 60 minutes. From
2026-12-24 at least one of them hit the limit on every main push, with no difference
reported, so `main` stayed red and a real failure was easy to miss. Pull requests run the
small corpus, so none of this showed before a merge.

A push now runs four shards of about 320 programs, about 30 minutes each at the same rate.
The compile minutes are the same; the cost is two more job set-ups. `determinism (1)`, the
name branch protection requires, is unchanged on pull requests.

Checked by listing each shard's programs: the four together are the full corpus, with no
program in two shards. (`examples/topology_app` is in every shard on purpose.)
