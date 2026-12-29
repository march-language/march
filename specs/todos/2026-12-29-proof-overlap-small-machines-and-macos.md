`[P3]` The proof overlap is unmeasured on macOS and on machines with fewer than 4 CPUs (2026-12-29)

An ordinary build forks after inference and proves in the child (`specs/features/proof-overlap.md`).
All its measurements come from one 4-core Linux machine: forgepm, 25.2 s to 20.7 s, peak memory
1.54 GB to 2.15 GB. Two things are not known.

- **Fewer than 4 CPUs.** The overlap is off there. With 2 or 3 it may still help, because the proofs
  spend part of their time waiting for z3, or it may only cost memory. Compare alternating
  `forge build` runs under `MARCH_PROOF_OVERLAP=0` and `=1`, five of each, on such a machine
  (`taskset -c 0,1` limits a build, but `MARCH_PROOF_OVERLAP=1` must then force it).
- **macOS.** The overlap is on there with 4 or more CPUs, but the fork of a process with a heap of
  about 1 GB has not been timed, nor the memory. The tests in the `proof-overlap` group run there in CI.

If either is slower, change the condition in `Proof_overlap.wanted`.
