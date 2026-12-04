# The `tokens` diagnostic card no longer produces a diagnostic (2026-11-19)

Found by the ocap phase 4 PR B final review fix wave. `scripts/error-cards/src/tokens.march`
is meant to show a missing capability with the call chain from `main`
(scripts/error-cards/README.md), but it declares `needs IO.Random` and `main` takes
`Cap(IO.Random)`, so `march --check` accepts it (exit 0, no output) on origin/main as
on this branch; `render.py` then fails, as designed, on a sample that demonstrates
nothing. (This wave only moved its raw `random_bytes` call to
`Authority.must(Crypto.random_bytes(16))`.)

What to do: drop the `needs IO.Random` line and the `Cap(IO.Random)` parameter so
the sample shows the missing capability again, re-render the cards, and update the
README's description of what the card shows to match the diagnostic printed now.

## Fixed (2026-12-04)

By 2026-12-04 the sample had already been moved to `fn main() needs IO.Console, IO.Random`,
which `march --check` still accepted silently, so `render.py` stopped on it. Dropping
`IO.Random` from the module's `needs` and from `main`'s clause makes it fail again with
`cap_ceiling` and `cap_grant_exceeded`; the second names the chain
`main → issue → make_token`. `render.py` renders all four cards again. The README now
describes those two diagnostics, points at the current duplication todo
(`2026-08-10-capability-diagnostic-duplication.md`), and says the compiler must be passed
as an absolute path (the script runs it from `src/`).
