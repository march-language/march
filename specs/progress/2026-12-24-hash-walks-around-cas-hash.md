# The hash walks around `cas-hash` hash each definition once (2026-12-24)

Package C2 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`.

## What was slow

`Pipeline.hash_module` computes the post-TIR artifact key. It is always read and stays as it is.
Around it the driver hashed the program three more times
(`specs/plans/audits/2026-12-21-tir-pass-audit.md`, item 5):

1. Before `cas-hash`, every PRE-opt function, into two "RPC admission" tables. One of them,
   `rpc_sig_hashes`, was written and never read.
2. After `cas-hash`, every post-opt function again (`add_hdef`). `hash_module` had just computed
   the same `Hash.hash_fn_def` on its way to the Merkle hash and thrown it away.
3. After that, every pre-opt function the optimizer removed, again (the fallback passes).

Each of these serializes a definition and runs BLAKE3 over it. The code was written twice, once
for `--compile` and once for `--emit-llvm`.

Who reads the tables:

- `remote_ref_hashes("Mod", "fn")`, which emission folds to a constant pair, and the registration
  of a `*__rpc_stub` function. Both read the pre-opt impl hash and the signature hash.
- Hot reload (`--hot-reload`, `--compile-so`): the baseline publish, the slot ABI table and the
  `.hcr_manifest`. They read the per-function table and the signature hashes, never the pre-opt
  impl table.

A program with neither reads nothing.

## The change

- `Pipeline.hash_module_with_base` returns, beside the hashed SCCs, each definition's own
  `Hash.hash_fn_def` by name. `hash_module` is that function without the table.
- `lib/cas/hash_tables.ml` (new) builds the three tables for both driver paths:
  - none of them when the emitted program has no `remote_ref_hashes` call and no `__rpc_stub`
    function and the build is not `--hot-reload` or `--compile-so`;
  - the post-opt entries from the base hashes `hash_module_with_base` kept;
  - the pre-opt impl table only when the program has an RPC reader; the fallbacks then reuse
    those hashes. A hot-reload build with no RPC reader hashes only the functions the optimizer
    removed.
- `rpc_sig_hashes` is gone.
- `--timings` has a new stamp, `hash-tables`, after `cas-hash`.

What did not change: the artifact key is the Merkle hash; a reload slot's identity is the
non-transitive hash; the RPC impl hash comes from the pre-opt definition for every function; a
function the optimizer removed, an RPC stub's base and a remote constant's target keep their
pre-opt fallback.

## Evidence that nothing moved

Base is `fb6018e2`.

- `scripts/oracle-base.sh ir`: IDENTICAL across 656 programs. Red first: with
  `MARCH_HASH_TABLES_PERTURB=skip` (the tables skipped whatever the program reads) it reports
  three changed programs, `rpc_hash_elim`, `rpc_hash_live` and `rpc_auto_enroll`.
- Base compiler, new compiler and new compiler with `MARCH_VERIFY_HASH_TABLES=1`, each with
  `--emit-llvm --dump-impl-hashes`, plain and with `--hot-reload <Mod>`: `.ll` and `.hashes`
  byte-identical in all 196 comparisons that compile. The corpus is 100 programs: every
  `test/native` and `demo` program with `remote_ref_hashes` or an `__rpc_stub` (12 comparisons
  register a stub, 16 fold a remote constant), the `hcr_*` fixtures, and a sample of `bench/`,
  `test/native` and `test/snapshots/src`.
- `MARCH_VERIFY_HASH_TABLES=1` runs the original three walks (`Hash_tables.reference`) beside the
  new path. A table that was built must equal the original, or the compile exits 2 and names the
  first difference. A table that was skipped is replaced by the original for emission, so the IR
  of a verify run is what the old compiler emits, and a plain run's IR must equal it.
  `test/test_hash_tables.ml` (suite `compiler`) does both over a remote constant, an RPC stub and
  a plain program, each plain, with `--hot-reload` and one with `--compile-so`. It shows both
  checks red first: a corrupted reused hash (`MARCH_HASH_TABLES_PERTURB=post` and `pre`) fails
  the verify run, and a wrong skip (`=skip`) changes the IR.
- The plan's guard, in the same test: a body edit to a leaf of `leaf <- mid <- top <- main`
  changes one `.hcr_manifest` line, the leaf's, and the Merkle hash of all four.
- `MARCH_DEBUG_CASFLAGS=1` (the `src=` digest of each key's input, comparable across compilers),
  `march query key` and `march query why-miss`, on that program before and after the leaf edit,
  plain and with `--hot-reload`: identical output from the two compilers, and the same
  `.hcr_manifest`.
- forgepm (`3775d56`), both compilers run in the same directory: the same `src=` for the
  source-level and the post-TIR key of the `forge build` compile (the post-TIR one folds the whole
  manifest) and of the `forge test` compile, and the same 7,341-line `.hcr_manifest`. Both
  compiles pass under `MARCH_VERIFY_HASH_TABLES=1`.
- `scripts/determinism-oracle.sh` passes; the `compiler`, `codegen` and `stdlib` suites pass
  (`test_cas`, `test_cas_b7`, the hot-reload suites and the RPC-constant fixtures are in them).

## Timing

forgepm `3775d56`, the compiler command and environment `forge` uses, warm caches, one body edit
per run (a new literal in `reserved_names()`), 3 runs a side, interleaved, seconds. The base
compiler carries one extra line for the measurement, a `hash-tables` stamp at the same point.

| compile | stamp | before (`fb6018e2`) | after |
|---|---|---|---|
| `forge build` (`--hot-reload`) | `cas-hash` minus `unwind` | 0.52, 0.48, 0.48 | 0.32, 0.40, 0.34 |
| | `hash-tables` minus `cas-hash` | 0.20, 0.19, 0.19 | 0.06, 0.06, 0.05 |
| | both | 0.71, 0.66, 0.66 | 0.38, 0.46, 0.39 |
| `forge test` (`--compile --test`) | `cas-hash` minus `unwind` | 0.64, 0.65, 0.69 | 0.32, 0.32, 0.30 |
| | `hash-tables` minus `cas-hash` | 0.46, 0.41, 0.44 | 0.01, 0.01, 0.01 |
| | both | 1.10, 1.06, 1.13 | 0.33, 0.33, 0.31 |

So about 0.27 s off the `forge build` compile and 0.77 s off the `forge test` compile, of
compiles that take 34 to 41 s on this machine. `llvm-emit` minus `hash-tables` is the same on
both sides within its noise (4.8 to 5.5 s, and 3.6 to 4.0 s).

The pre-opt walk used to land in the `cas-hash` stamp. What is left of it now lands in
`hash-tables`, so `cas-hash` minus `unwind` is `hash_module` alone, and
`scripts/compile-time-bench.sh`'s TIR bucket (which ends at `cas-hash`) no longer holds any of it.

## For B5 (the object store), which takes this block over

- The per-function hashes for emission come from one call,
  `March_cas.Hash_tables.for_build ~hot_reload ~base ~pre_opt tir h_sccs`, at both driver sites.
- `Pipeline.hash_module_with_base`'s table is every post-opt definition's own (non-Merkle)
  `Hash.hash_fn_def`, by name. Use it instead of hashing a definition again.
- A program's RPC readers are found by `Hash_tables.reads_rpc_hashes` on the module handed to the
  emitter. A new reader of `remote_impl_hashes` or `remote_sig_hashes` in `lib/tir/llvm_*.ml` must
  be added there, or it reads an empty table in a build without the old ones.
  `test/test_hash_tables.ml` catches that for a program in its corpus.

## Left open

Under hot reload `hr_slot_hashes` then replaces every impl hash in the table with a canonical one
(a second serialization of each function). That is C3d of the plan.
