# A user top-level fn named like a Prelude fn shares its capability row (2026-11-21)

Found by the ocap phase 5 final review (pre-existing, not introduced by phase 5).

A program that declares a top-level `fn map()` that reads a file, and elsewhere writes
`restrict IO.Console do println("x") end`, is refused with "`println` needs `IO.FileRead`".
`MARCH_DUMP_CAP_ROWS=1` shows the program's `map` and Prelude's `map` (stdlib/prelude.march)
share one bare row key (`cap-row map caps=[IO.FileRead] deps=[f,xs]`); Prelude's `show`
reaches `map`, so `println` inherits `IO.FileRead`. The same keying also feeds per-function
`needs` bounds and `march caps`, so they over-report the same way.

What to do: key capability rows by module-qualified name for Prelude/stdlib fns (as other
modules' fns already are), and pin it with a `test_restrict_reach` case and a `needs`-bound
case using a user fn named `map`.

## To check when fixing (added 2026-11-23)

A reading of `record_body_caps` (lib/typecheck/typecheck_caps.ml, about line 1085) suggests the
shared key is also added to `env.stdlib_fns` when the Prelude function's span is seen, which
would make a user function of the same name transparent to the `--check` ceiling
(`check_stdlib_mediated_ceiling`), not only merge the rows. This is not confirmed: a user
`fn map` that calls `println` in a module with no `needs` line is still reported (`cap_needs`,
tried on a build of `4744a0830`). The ceiling path through a nested module was not tried. The
same bare-name match exists in lib/driver/cap_static.ml (`prelude_fns`); fix the three places
together.

## Resolved (2026-12-10)

The row merge was the visible half of a real name collision: compiled, a user `map` replaced
the Prelude's `map` inside `impl Show(List)`, and `println([1, 2])` crashed with SIGSEGV
(interpreted it printed correctly). `Prelude_collision` scanned only top-level Prelude `DFn`
bodies, so a name called only from a Prelude `impl` body was never flagged.

- `stdlib/prelude.march`: `impl Show(List)` walks the list itself instead of calling bare
  `map`, so `map` stays shadowable (the checker's documented promise).
- `lib/modules/prelude_collision.ml`: `internally_referenced_names` also scans Prelude `impl`
  method bodies.
- `lib/typecheck/typecheck_caps.ml`: `claim_entry_key`. An entry-level user fn whose bare key
  the Prelude already recorded (known by its `stdlib_fns` mark, since the Prelude is checked
  in an earlier call) replaces the Prelude's row instead of merging into it, and is no longer
  marked transparent. Chosen over re-keying every Prelude fn as `Prelude.f`, which would have
  changed every chain the diagnostics print.
- `lib/driver/cap_static.ml`: the compiled ceiling's see-through Prelude names exclude a user
  entry fn of the same name (as `host_scope_findings` already did).

Tests: `test/test_compiler.ml` "prelude-named user fn: restrict accepts" / "needs bound
accepts", "user map keeps the Prelude's Show(List)", "prelude collision: impl bodies are
scanned"; `test/test_cap_ceiling.ml` "Prelude-named user fn is not charged to println" / "is
still charged when reached".
