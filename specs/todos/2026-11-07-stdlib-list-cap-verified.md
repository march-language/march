`[P3]` `List` cannot declare `cap verified` yet: checked as its own entry, one thing still fails.

Found 2026-11-07 in the `cap verified` pass over List, Option, Result and Math
(`specs/progress/2026-11-07-stdlib-cap-verified-pass.md`). Option, Result and Math now
declare it. In an ordinary program List is already clean: its obligations are 37 proved,
28 trusted (the manifest-admitted lemmas), 0 skipped, 0 violated (`--refine-report-sites=all`
rows in `stdlib/list.march`). But a stdlib module's `cap verified` is enforced by checking the
module as its own entry (`march --check --stdlib-source stdlib/list.march`, the CI
conformance job and the `reflect-stdlib-sweep` "checks clean" case), and there List fails:

1. (Fixed, see `specs/progress/2026-12-16-stdlib-source-own-file-rule.md`: `reverse` is
   no longer ambiguous when `List` is the entry.)
2. **A capability error under `cap verified`:** `List.par_map`'s `task_spawn` asks for
   `needs IO.Spawn` (`stdlib/list.march:461`), which `List` does not declare. Decide whether
   `par_map` belongs in `List` (it is the module's only effect) or `List` declares the need.

Done when `stdlib/list.march` declares `cap verified`, checks clean as its own entry, the
`reflect-stdlib-sweep` list of expected verified modules includes it, and the CI conformance
skip ceiling drops by the nine sites.
