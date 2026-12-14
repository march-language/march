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

## Fixed 2026-12-14

The 13 "does not parse" refusals had four causes, all in `lib/format/format.ml`:

- **`$x` in `stdlib/map.march` / `stdlib/hash_map.march`.** `k -> v -> Bool[p] needs c`
  parses as `k -> (v -> Bool[p] needs c)` (`Parser.attach_needs` puts the set on the innermost
  arrow), so `definer_chain` stopped at the `TyNeeds` and printed the parser's expanded form,
  whose `$x` binders cannot be lexed. The walk now steps through that one set and prints it
  after the shorthand.
- **The 9 `test/cap_conformance/` files.** A type's capability set was printed with
  `Ast.show_needs`, which shows a scope's raw encoding (`IO.FileRead(/srv/)`). The formatter
  now prints it with `Cap_request.scoped_text`, as it already did for a function's own bound.
- **`p19_app_on_start_supervisor_spec.march`.** The grammar reads an `app`'s `on_start` and
  `on_stop` before its body; the formatter printed them after.
- **`forge/tasks/notebook.march`.** `let` takes a `simple_pattern`, so `let (CellResult(a, b))
  = r` needs its parentheses; they were dropped. `let`, `let?` and `let*` now keep them for
  any pattern that is not a name, `_`, a literal, a record or a tuple.

Tests: four cases in `test/test_fmt.ml` (one extends the two-argument definer test, three are
round-trip sweep shapes); each fails on the old formatter.

Sweep over all 2827 tracked `.march` files: 2744 format; the other 83 are files that do not
parse themselves (reject fixtures, and files written with syntax the parser now refuses), so
`march fmt` reports their syntax error. No formatter refusal is left.
