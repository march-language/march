`[P3]` Follow-ups to the default unit split (2026-12-24)

Filed with `specs/progress/2026-12-24-march-units-default.md`, which made a
split build the default for dev builds (`default_units` in `bin/main.ml`:
one unit per 2,500 of TIR weight, at most 8).

1. **Revisit the cap when emission is parallel (B2b).** The cap is 8 because
   more units only add `llvm-emit` time while one thread writes every unit
   (`test_cluster_node`: 1.2 s whole, 1.4 to 1.9 s split). Once units are
   emitted in parallel, measure 16 on a machine with more than 8 cores and
   raise `units_default_max` if it pays. The rule must stay a function of the
   program alone, or the resolved count has to join the CAS tag
   (`codegen_cas_tags`: unset has no tag today).

2. **Stale `<file>.u<k>.ll` after a one-unit build.** A split build leaves
   `<file>.ll` and `<file>.u<k>.ll`. `write_unit_lls` removes higher-numbered
   leftovers only when the new build is itself split, so a later one-unit
   build of the same file (`MARCH_UNITS=1`, `--release`) leaves the old
   `.u<k>.ll` beside a fresh `<file>.ll`. Nothing reads them, but a person
   looking at the directory sees IR from two builds. Remove them on a one-unit
   build too.

3. **Cross builds were not exercised split.** A `--target` build compiles its
   units with the same driver and flags as the one-unit command, but a program
   large enough to split was not cross-built here (no `zig` on the machine).
   Cross-build forgepm or `test/stdlib/test_dataframe.march` for
   `linux/amd64` from macOS and run it.

4. **`--emit-llvm` alone does not show what `--compile` builds.** It writes
   one file with the switch unset, so the tools that read `<file>.ll` keep
   working. To see the split IR, pass `MARCH_UNITS=<n>` or read the files a
   `--compile` leaves. If that surprises people, add an `--emit-llvm` note
   to its output when the matching `--compile` would split.
