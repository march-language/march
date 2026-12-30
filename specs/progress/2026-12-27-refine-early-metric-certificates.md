# One refinement pass instead of two: simple metrics are decided before the encoder (2026-12-27)

Closes the todo "A second refinement pass on every build: keep the metric certificates between
builds?" (filed 2026-12-25). Follows `specs/progress/2026-12-26-refine-install-shared-analysis.md`.

## The problem

A function is reflected only if the checker knows it terminates (rule R2). A written
`@[decreases]` metric was decided by the final walk, long after the encoder was built. So a
program with such a function ran the whole refinement pass, threw the diagnostics away, and ran
it again with the certificate known. bastion has seven such functions, so every program that
depends on bastion paid for two passes.

## Why not the stored certificates the todo proposed

The todo's last design kept certificates between builds as hints, and proved each one again with
the function's own equation left out of the queries at its metric sites. That is not enough. A
query at a metric site also assumes facts that other proofs supplied: a callee's return contract,
a lemma, an element return. In a seeded pass those proofs may themselves have used the function's
equation, so the certificate could rest on itself through them. (This is an argument from the
code. The design was never built, so no wrong program was made from it.) Fixing it would mean
tracking which facts depend on which certificate, in the path every query takes.

## What was done

Bastion's seven metrics need only the guards around the call: `shard_snaps(..., k - 1, ...)` under
`k >= 0` with `@[decreases(k + 1)]`. So `Refine_check.early_metric_certs` decides the written
metrics before `Refine_reflect.install`, in the same build. Nothing is stored.

It walks only the functions that hold a metric site, with less than the ordinary walk has:

- reflection is off (the encoder does not exist yet), so there is no equation to be circular with;
- every callee's return contract is removed. This matters: at that point no contract has been
  checked yet, so a false one would be believed;
- no lemma, induction hypothesis, constructor, handler or `impl` contract is registered, and no
  measure has axioms;
- the solver process, its health counters and the ledger are private to the walk.

What is left is the path to the call, the caller's own parameter refinements, and asserts proved
on the way. These are a subset of the facts the first pass of the old route has, so nothing is
certified early that the old route would not certify. A metric that is not proved early takes the
old route.

Two rules keep the result equal to the old route's:

- **A metric search that succeeds restarts the check without early certificates.** After the walk
  the checker searches for metrics nobody wrote. In the early pass it has more functions
  reflected than on the old route, so it could succeed where the old one fails. A search that
  finds nothing needs no restart: the old route's has fewer facts.
- **A failed search leaves nothing behind.** Its attempts were recorded in
  `Reflect_state.check_frontier`, the list of functions some proof unfolded. That list feeds the
  hot-reload slot hashes. The old route's second pass reset it; with one pass it stayed, and the
  slot hash of `Array.trie_slot` in forgepm changed. The refine, types and ir oracles do not
  compare a `--hot-reload` manifest. A comparison of forgepm's `--hot-reload` IR found it.

`MARCH_REFINE_EARLY_CERTS=0` turns the early walk off (an A/B switch, not a user setting).
`MARCH_REFLECT_DEBUG=1` prints one `reflect-early:` line per function certified early.

## Numbers

forgepm `0ace563`, body edit, warm VC cache, 4-core Linux VM, z3 4.16.0. One binary, the switch
off and on, rounds alternating with the order flipped. Median (range); the last column is the
median of the per-round differences.

| | off | on | difference |
|---|---|---|---|
| refinement stage of the compile, 6 rounds | 9.34 s (7.99 to 10.99) | 5.20 s (5.06 to 5.63) | 4.21 s (2.93 to 5.75) |
| `march check`, wall, 5 rounds | 21.5 s (20.7 to 23.3) | 17.8 s (17.3 to 19.4) | 3.4 s (2.8 to 5.5) |

The early walk costs 0.25 s. The saving is larger than the 2.5 s the todo predicted from one
quiet run; the machine was slower here (the todo's run had a 6.75 s stage with two passes), so read the difference, not the totals.

## Guards

- Test group `refine-early-certs`: each fixture is checked by both routes, and diagnostics,
  certificates and the hot-reload frontier must be equal. It covers a metric that needs a callee's
  contract, a false contract that would certify a function that never ends, a metric that needs
  another reflected function, a user `negate`, and both search rules.
- RED: with the contracts left in, the contract test fails and the function that never ends is
  certified. With the frontier not put back, the hot-reload test fails.
- forgepm, off against on: diagnostics, `march check` output, `--hot-reload` LLVM IR (1 046 259
  lines, the manifest included) and `--dump-impl-hashes` are byte-identical.

## Left

A metric that needs a callee's contract or another function's equation still takes a second pass:
`specs/todos/2026-12-23-refine-late-certificate-reruns-whole-check.md`.
