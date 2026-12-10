# Grant extern guard: two follow-ups

Logged 2026-11-24 from the scoped re-review of the phase 6 final-review fixes (`386ed9ba9`). None
weakens the static check (`--check` still fails for a granted package that reaches an extern
without `IO.Foreign`); each is a run-time or tooling inconsistency.

2. **The stdlib's JS externs under `--target js`.** `dom`, `canvas`, `audio` (`Cap(Ffi)`) calls
   are guarded on `--target js` when grants are active. If their stdlib rows do not carry
   `IO.Foreign`, `--check` can pass while the run panics with an `IO.Foreign` refusal.
   Unverified; check the rows and add a conformance fixture.
3. **`march repl FILE` preload verdict and early-phase errors.** `Dep_grants.preload_check_verdict`
   loads on exit 1 whenever a rendered diagnostic is present. An exit 1 from a phase that stops
   before typecheck (parse, desugar, resolve) therefore also loads; harmless only if the REPL's
   own load stops on the same error. Verify, and refuse if not.

Item 1 (a module-level extern value in a granted package was not eta-wrapped) was fixed
2026-12-10: `Auth_rt.grants`' and `captures`' `named_value` take an extern of the module, and the
interpreter's `capture_named_value` wraps a module-level `VForeign` under the grant. Test:
test_dep_grants "a module-level extern value is framed". A zero-parameter extern read as a value
is a separate typing bug: `2026-12-10-zero-arg-extern-value-typed-as-result.md`.
