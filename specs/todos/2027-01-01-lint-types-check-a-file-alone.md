`[P3]` # `march lint-types` checks each file alone

**Filed:** 2027-01-01.

`types_of` (`lib/lint/lint.ml`) typechecks one file without the standard library or the project's other
files. A call into another module has no known type there, so three rules of `forge lint` miss findings:

- `style/state-bounds`: `fn has(xs, x) do List.member(xs, x) end` has the bound `Eq(a)`, unreported.
- `safety/discard-result`: a discarded `File.write(...)`.
- `dead-code/unreachable-after-diverge`: code after a call of another module's `Never` function.

**Fix idea.** Load the files as `march facts` does (`run_check_cmd` in `bin/main.ml`), which resolves
siblings and dependencies, and check the project once. More findings will appear in projects that
lint clean today.
