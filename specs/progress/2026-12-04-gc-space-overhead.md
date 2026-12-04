# The compiler runs with `space_overhead` 200 (2026-12-04)

Phase 0, item 8 of `specs/plans/incremental-compiler-plan.md`. **A proposal: the maintainer decides
whether the trade is worth it.**

`bin/main.ml` now calls `Gc.set { space_overhead = 200 }` at startup, unless `OCAMLRUNPARAM`
already sets `o=`. OCaml 5's default is 120.

## Measurements

The "after" compiler is all of Phase 0 except lld (main plus #1408). The four workloads ran
interleaved, three rounds, at load average 3–4.5. Each figure is the median wall time; the
change is relative to the default.

| `OCAMLRUNPARAM` | topology compile | test_dataframe compile | depot `check` | forgepm `check` | peak RSS |
|---|---|---|---|---|---|
| default (`o=120`, `s=256k`) | 5.82 s | 4.50 s | 4.04 s | 10.29 s | 546 / 440 / 460 / 342 MB |
| `o=200` | 5.61 s (−4%) | 4.35 s (−3%) | 3.88 s (−4%) | 10.03 s (−3%) | 571 / 468 / 477 / 431 MB |
| `s=1M` | +1% | +1% | +1% | 0% | ≈ default |
| `s=4M` | +3% | +2% | +5% | 0% | +1% to +6% |
| `s=1M,o=200` | −2% | −4% | −3% | −3% | +3% to +28% |
| `s=4M,o=200` | −2% | −3% | 0% | −1% | +4% to +32% |

How each workload ran:
- **topology and test_dataframe:** `--compile --opt 0`, after a one-line edit that changes a
  string literal, so neither CAS level hits.
- **depot `check`:** every file of depot 0.4.0's `lib/`.
- **forgepm `check`:** every file under forgepm's `lib/`. main rejects it with errors, so this
  covers parse, import resolution and typecheck only.

All runs used one private `HOME`, z3 4.16.0, on macOS arm64.

## Reading it

- `o=200` is the only setting that helps: 3–4% of wall time on every workload.
- It costs 4–6% more peak RSS on the compiles and the depot check, and 26% on forgepm's check.
- A larger minor heap (`s=`) never helped. The `s=1M` and `s=4M` columns are within noise or
  slower.

To get the old pacing back, set `OCAMLRUNPARAM=o=120`.
