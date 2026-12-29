# The proofs beside the work that follows them

The compiler typechecks a program, then proves its refinements, then lowers it, emits code and
links. Nothing after the proofs reads what they computed: they accept or reject the program, and
they print. So an ordinary build runs them in a second process, beside lowering and emission, and
waits for them before the link. `march check` runs them beside its capability check in the same
way.

## Where the code is

| Part | File |
|---|---|
| The fork, the held output, the join, stopping | `bin/proof_overlap.ml` |
| Which builds overlap; where a compile starts and joins | `bin/main.ml` (`refine_skip_stdlib_bodies`, `compile`, `run_check_cmd`) |
| The join before the link | `bin/stage_backend.ml` |
| Tests | `test/test_proof_overlap.ml` (suite `compiler`, group `proof-overlap`) |
| Both modes compared over a corpus | `scripts/proof-overlap-oracle.sh` |

## What changes for a user

Only the time. The text, its order, the exit status, the binary and the cached replay are those of
a build that proves first.

| Variable | Effect |
|---|---|
| `MARCH_PROOF_OVERLAP=0` | Prove first, then lower and emit. |
| `MARCH_PROOF_OVERLAP=1` | Overlap whatever the number of CPUs, and under `--timings`. |
| unset | Overlap on a machine with 4 or more CPUs, without `--timings`. |

The variable is not in any cache key, so the two modes share every cache.

## Which builds overlap

All of these must hold:

- it is a `--compile` that uses the source-level cache, or a plain `march check`. A switch that
  prints from the front end or dumps a stage turns that cache off, so such a build proves first.
  `march caps`, `march facts` and `--obligations` print what the proofs return, so they prove first
  too;
- `refine_skip_stdlib_bodies` allows leaving the stdlib's proofs out. That condition lists every
  flag and variable that reads the proofs' results, and an unhealthy z3. **Hot-reload builds**
  (`--hot-reload`, the node and its patches) are in it: a slot's hash contains the logic hash of a function
  a proof unfolded, which only the process that ran the proofs knows;
- the program has no error yet.

**If you add a reader of proof results after inference, add its switch to that condition.** A
parent that overlaps sees empty tables, with no error.

## The rules

1. **Nothing visible before the proofs pass.** `Proof_overlap.join ()` comes before the link, before
   a cached binary is copied out, before a JS output is written and before an output directory is
   created. IR files are published through `Proof_overlap.settle`, and an old IR file is removed
   through `when_passed`. Stores keyed on content (object units, the VC cache) are written early.
2. **The child prints the front end's diagnostics.** The parent's stdout and stderr go to
   temporary files until the join, including what clang writes. If the proofs pass, both texts are
   printed. A mark in the parent's output buffer shows where the child's text goes: a build that
   proves first leaves that text in the buffer, and a program it runs can write before it. If the
   proofs fail, the parent's text is dropped and the exit status is 1.
3. **Every exit joins.** `start` registers the join with `at_exit`, so an error in lowering waits
   for the proofs before it is shown.
4. **No answer is not a pass.** If the fork fails, or the child dies or exits in any way but the
   two agreed statuses, the parent runs the proofs itself.
5. **Stopping stops everything.** SIGINT and SIGTERM kill the child's process group (z3 is in it),
   the emit workers and the unit compiles.

## Known differences

If the compiler is killed with SIGKILL, the child finishes its proofs and exits, and the temporary
directory (`march-proofs*`) stays.

On a terminal, a clang that runs while the output is held writes to a file, so its own warnings
have no colour. The compiler's diagnostics keep theirs: that choice is made at start-up.
