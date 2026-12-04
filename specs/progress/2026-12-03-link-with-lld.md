# Native Linux builds link with lld when it is on PATH (2026-12-03)

Phase 0, item 6 of `specs/plans/incremental-compiler-plan.md`.

Linking forgepm with the compiler's own link line took 0.26-0.28 s with the
default linker and 0.10 s with `-fuse-ld=lld` (warm), about 0.17 s off every
build.

The compile driver now appends `-fuse-ld=lld` to the final clang command
when all of these hold:
- the link is for Linux and the target is `Native` (not a `zig cc` cross
  build, whose glibc-floor rules the comment in `parse_target` describes);
- not `--static`, not a sanitizer build, not a `--hot-reload` server, not a
  `--compile-so` patch (their export / undefined-symbol rules were not checked
  under lld);
- an executable `ld.lld` is on `PATH` (`ld_lld_on_path`, looked up once);
- `MARCH_NO_LLD` is unset (an escape hatch for A/B runs).

macOS keeps ld64. The CAS key is unchanged: the linker does not change what
the program does, and two link outputs of one input are interchangeable.

Verification: CI's Linux jobs (native test rules, `bench-gate`) and
`scripts/determinism-oracle.sh`, which needs the binaries to be stable run to
run, not byte-identical across linkers.
