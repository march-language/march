# forge's check cache is never written for a project with warnings

**Filed:** 2026-12-02. Measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md` §12.

`Cmd_build.check_all` (`forge/lib/cmd_build.ml:787-818`) skips `march check` on a repeat build
only through a `.clean` marker, and writes it only when the check reports zero errors **and zero
warnings**. A project with any warning (forgepm has 14 unverified-refinement hints) re-runs the
full check on every `forge build`, even with nothing changed: 120 s on forgepm.

Fix: cache the warnings too. Store the rendered diagnostics next to the marker and replay them on
a hit, as the compiler's own CAS already does for diagnostics (parent plan B7.1,
`Cas.store_diagnostics`). Check: a no-change `forge build` of a project with warnings prints the
same warnings and doesn't run `march check`.
