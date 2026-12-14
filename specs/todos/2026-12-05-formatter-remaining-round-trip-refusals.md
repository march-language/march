`[P3]` Formatter: 66 repository files still fail the round-trip check

Filed with `specs/progress/2026-12-05-formatter-keeps-comments-forge-format-in-process.md`.
Formatting every `.march` file in the repository with `format_source_checked` refuses 66
(nothing is written for them, so nothing is lost; the file just stays unformatted):

- 53 "parses to a different program", 35 of them under `test/native/`, 13 under
  `test/cap_conformance/`. Actor declarations are a known cause
  (`specs/progress/2026-11-07-formatter-actor-decl-round-trip.md`,
  `specs/progress/2026-11-13-formatter-drops-actor-attributes.md`).
- 13 "does not parse", e.g. `stdlib/map.march` and `stdlib/hash_map.march`
  (`Unexpected character: $`), `forge/tasks/notebook.march`,
  `specs/lang/grammar/parse/p19_app_on_start_supervisor_spec.march`.

Done when the sweep reports no refusal, or each remaining one has its own todo.

## Update 2026-12-14

After the actor fix, a sweep over all 2825 tracked `.march` files (copied, then `march fmt`)
refuses 13, all "the formatted output does not parse": `stdlib/map.march` and
`stdlib/hash_map.march` (`Unexpected character: $`), `forge/tasks/notebook.march`,
`specs/lang/grammar/parse/p19_app_on_start_supervisor_spec.march`, and 9 under
`test/cap_conformance/` (`capture_*`, `restrict_*`, `task_inherits_capture`). None is
"parses to a different program" any more.
