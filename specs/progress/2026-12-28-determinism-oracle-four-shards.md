# The full determinism corpus runs as four shards

On pushes to `main` the `determinism` job runs `scripts/determinism-oracle.sh --corpus all`. Its
corpus had grown to about 1,270 programs, and both of its two shards hit the 60-minute step limit on
nearly every push. They last both passed on 2026-12-23 (`06c8229b`). A shard that times out prints
no result, so a real difference would have looked the same. `ci.yml` now runs four shards.
