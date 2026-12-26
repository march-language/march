# Docs: a guide to the Datalog tooling

`docs/datalog-tooling.md` ("Asking questions about a project") takes one small project through
`forge why`, `forge tree --cycles`, `forge audit --why`, `forge facts --why-cap`,
`forge facts --rules`, project rules in `forge check`, and contracts as facts. It opens with a
primer on writing Datalog rules and ends with the same rules in a March program, as a checked
`~dl` literal over `derive Relation` types.

- Every command output on the page was recorded from a real run on that project. Paths are
  shortened to `/home/me/shop`.
- The page is a Scroll notebook (`scrollmd: true`): two March cells run, and
  `scripts/gen-scrollmd.py --check` covers them in CI.
- Linked from `docs/index.md`, `docs/datalog.md` and the "Program facts" section of
  `docs/tooling.md`, which stays the reference for every relation.
