# The proofs run beside code generation (2026-12-29)

R1a of the resident-compiler plan (`2026-12-29-resident-compiler-plan.md`, not on `main` when this
landed). How it works, which builds do it and the rules it keeps:
`specs/features/proof-overlap.md`.

An ordinary `--compile` forks after inference. The child proves and renders the front end's
diagnostics; the parent lowers, emits and runs the unit compiles, and waits before the link.

## What the plan had wrong or left open

- **The order of today's text is not the order it is printed in.** The front end's diagnostics stay
  in OCaml's stderr buffer until the next flush, so with stderr in a file clang's
  `overriding the module target triple` warning comes out first. Printing the child's text at the
  join put it before clang's. `Proof_overlap.mark` reproduces the old order.
- **The emit workers' `space_overhead` is wrong for the proof child.** The proofs allocate much more
  than an emit worker. On forgepm it cost memory (peak 2.20–2.27 GB for the whole build, against
  2.09–2.11 with 120) and saved no time, so the child keeps the compiler's own setting.
- **Killing a unit compile did not stop clang.** `sh -c "clang ..."` keeps clang as a child of the
  shell. The command is now `exec`ed.
- **Readers of proof results.** Only `bin/` links the refinement checker (and the LSP). After
  inference two places read it: `hr_abi_sigs` and the manifest, both empty without `--hot-reload`.
  A bare `--compile-so` reads neither, and nothing on the JS, WASM or `--test` paths does. So the
  existing condition (`refine_skip_stdlib_bodies`) needed no addition.
- Erasing lemmas and ghost code comes before the fork. When it fails, today's build prints that
  message alone.
- `--topology` errors come before the front end's diagnostics today, so the parent asks for the
  child's text to be left out when it meets one.

## Not done

- A `--timings` build proves first unless `MARCH_PROOF_OVERLAP=1`.
- Machines with fewer than 4 CPUs were not measured; they run as before.
- `fork` with a large heap was not measured on macOS.
