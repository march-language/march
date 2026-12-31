# `march check` runs its proofs beside the capability check (2026-12-29)

R1b of the resident-compiler plan. `run_check_cmd` forks once the program typechecks
(`bin/proof_overlap.ml`, as the compile does): the child proves and prints the front end's block,
the parent lowers for the allocation contracts and the capability ceiling, and they join at the end.
`march caps`, `march facts` and `--obligations` print what the proofs return, so they run as before.

## Measured, R1a and R1b together

forgepm `0ace563`, 4-core Linux cloud machine, dev `forge build` after a body edit, the dependency
typecheck layer hitting in both calls of every build. 7 pairs, the two modes taking turns:

| | `MARCH_PROOF_OVERLAP=0` | default |
|---|---|---|
| `forge build`, median (range) | 25.20 s (21.27–28.08) | 20.69 s (18.28–21.96) |
| `march --compile` | 25.04 s (21.12–27.91) | 20.50 s (18.10–21.77) |
| `march check` | 18.83 s (17.38–21.87) | 14.45 s (11.94–15.52) |
| peak memory of the process tree (PSS), 3 builds each | 1.53–1.55 GB | 2.14–2.16 GB |

The overlapped build was the faster one in every pair. The same source built both ways, with the
artifact and object stores emptied in between, gave the same binary (SHA-256), twice.

The machine is slower than the one the plan measured on (14.0 s to 10.7 s), so the saving in seconds
is larger and in proportion smaller (18% against 24%).

## Tests

`test/test_proof_overlap.ml`. Each rule was broken on purpose, one at a time, and a case failed each
time: no join before the link, hot-reload builds overlapping, the child killed without its group,
unit compiles not stopped, a dead child taken as a pass, IR published for a rejected program, an old
IR file removed early, the replay log without the child's text, an output directory made early, and
an exit that does not wait. With hot reload overlapping, the slot hash of a function a proof unfolds
did change and its `logic=` field was gone.

`scripts/proof-overlap-oracle.sh` compares the two modes over `test/errors`, `test/native`, `bench`,
the snapshot sources and `specs/lang/refine/reject` (programs only the proofs reject). Comparing
`--check` output with `MARCH_PROOF_OVERLAP=1` shows nothing: `--check` never overlaps, so
`scripts/refine-oracle.sh` and the `errors` suite run the same code in both modes.
