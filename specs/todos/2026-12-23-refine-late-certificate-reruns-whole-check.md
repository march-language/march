# A late metric certificate still runs the whole refinement pass twice

**Filed:** 2026-12-23, from the A2 profile (`specs/progress/2026-12-23-refine-second-pass-reuse.md`).

A reflected function whose only blocker is a metric certificate (reflection R2) is certified by
the final walk, after the encoder was built, so `Refine_check.check_module` runs
`check_module_pass` a second time with the certificate seeded (`Refine_reflect.seed_certs`).
bastion has ten such functions (`pubsub_model.march`, `topic_subs.march`, `pubsub.march`,
`json_escape.march`), so every program that depends on bastion pays two passes:
`MARCH_REFLECT_DEBUG=1` prints one `reflect-recheck:` line per function.

After the 2026-12-23 change the second pass no longer rebuilds the prepared module, the
termination graph or the witness environment, but it still repeats the rest. On forgepm
(body edit, warm VC cache, zero solver queries) each pass is about 2.3 s:
registration 0.4 s, `Refine_reflect.install` 0.4 s, the lemma and element-return gates 0.5 s,
`collect_all_defs` and the induction-hypothesis walk 0.4 s, the final walk 0.65 s.

**2026-12-25** (`specs/progress/2026-12-25-refine-stage-fixed-work.md`): the second pass no
longer reduces `@[by_reduction]` lemmas or builds interpreter environments, and several scans
both passes made are indexes. On forgepm the second pass is now about 2.1 s and the first about
3.7 s (it builds the termination graph and the environments). What still runs twice, per pass:
`Refine_reflect.install` 0.5 s, `gate_unverified_posts_ih` 0.35 to 0.75 s, the final walk 0.85 s,
the lemma gates and manifest 0.15 s, `collect_all_defs` and the tables 0.13 s. Keeping the
certificates between builds is a design question of its own:
`specs/progress/2026-12-27-refine-early-metric-certificates.md`.

**2026-12-26** (`specs/progress/2026-12-26-refine-install-shared-analysis.md`): `main` had
grown since (the stage was 8.4 s again, `Refine_reflect.install` 1.3 to 1.5 s per pass). The
two analyses of one `install` now share their certificate-free part. On forgepm the first pass
is about 4.2 s and the second about 2.5 s of a 6.75 s stage. Per pass: `Refine_reflect.install`
0.75 s, `gate_unverified_posts_ih` 0.8 s and 0.4 s, the final walk 0.9 s and 0.7 s, the lemma
gates and manifest 0.15 s, `collect_all_defs` and the tables 0.13 s. The design question of
keeping the certificates between builds now has a proposal that proves each one:
`specs/progress/2026-12-27-refine-early-metric-certificates.md`.

**2026-12-27** (`specs/progress/2026-12-27-refine-early-metric-certificates.md`): a written metric that follows from the guards
around the call is now decided before `Refine_reflect.install`, so bastion's functions no longer
cause a second pass (forgepm's stage: 9.3 s to 5.2 s, median). What remains is a metric that needs a
callee's return contract or another function's equation. No program we measure has one.

Ideas, none measured:
- Keep the first pass but limit its final walk to the decls holding metric sites. This changes
  what a cold second pass reads from the VC cache (a cached counterexample loses a model value
  that contains a newline, `Vc_cache.result_of_string`), so compare diagnostics cold and warm.
- Share more between the passes: everything before `Refine_reflect.install` that reads only
  the module (the measure and sort registration).

Guard: `scripts/oracle-base.sh refine`, `scripts/run-tests.sh refinecheck` (group
`refine-pass-memo`), the error corpus.
