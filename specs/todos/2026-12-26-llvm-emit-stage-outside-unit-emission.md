`[P2]` What is left of the `llvm-emit` stage once units are left out (2026-12-26)

Filed with `specs/progress/2026-12-26-emit-skip.md`, which has the
measurements. On forgepm's `forge build` (a `--hot-reload` shell node, 8
units, 4 cores), after a body edit with 7 of 8 units left out, the stage
between the `hash-tables` and `llvm-emit` stamps is about 3 s. None of it is
the emission of a unit that did not change:

| part | seconds | what it is |
|---|---|---|
| before `Stage_backend.run` | about 1.0 | `hr_slot_hashes`, `hr_store_sources`, `hr_canon_type_sigs`, `hr_abi_sigs`, `make_hcr_manifest` (walks the pre-opt TIR for callers) and the post-TIR key, in `bin/main.ml` between the two stamps |
| the prepass | 0.5 to 0.6 | `Llvm_prepass.prepass`: the fact tables, the mutual-TCO groups |
| pre-emit keys | 0.25 | marshal and BLAKE3 of the unit view and of every function |
| the shared unit | 0.7 to 0.8 | unit 0's own functions (an eighth of the program under the size split) and `Llvm_shared.emit_shared` |
| the driver's rewrites | 0.3 to 0.5 | the manifest and shell-identity globals, `finish_ir` on the shared text |

`MARCH_EMIT_PROF=1` prints the parts from the prepass on.

Ideas, largest first:

1. **The hot-reload tables before the back end (1.0 s).** They are computed
   on every build and most of their inputs did not change. `make_hcr_manifest`
   scans every function of the pre-opt TIR. Time each (`--timings` has one
   stamp for all of them, `llvm-emit`), then cache per function on the impl
   hash, as `lib/cas/hash_tables.ml` does for the hash tables.
2. **The shared unit holds user functions** (`specs/todos/2026-12-24-shared-unit-changes-on-every-edit.md`).
   With the program-wide tables in a unit of their own, unit 0's functions
   become a unit that can be left out.
3. **The prepass.** `find_mutual_tco_groups` and the signature tables are
   rebuilt from the whole module. They are functions of the same things the
   pre-emit key hashes; nothing caches them.
4. **Keys.** `Marshal` of every function body, then BLAKE3. The per-function
   impl hashes of `cas-hash` are not usable as they are (they do not cover
   variable names, which the IR text has), but one pass could feed both.

**Before working on this (2027-01-01):** on a dev `forge build` of forgepm on 4 cores, 2 s less emission made
the whole build 0.1 s faster, because the proofs and `march check` run beside it and end later
(`2026-12-26-pre-emit-key-hashes-signatures-and-types-whole.md`). Time the whole build, not the stage.
