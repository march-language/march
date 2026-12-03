# `IO.Registry` operations have no run-time check (2026-11-19)

Found by the ocap phase 4 PR B final review (Minor 7). `Actor.register`,
`Actor.unregister`, `Actor.whereis` and `Actor.registered`
(`stdlib/actor.march`) are charged `IO.Registry` at compile time and judged
against name scopes, but run no `Authority.check` and return no `Result`, so a
narrowed launch (`MARCH_GRANT`) or a scoped function `needs IO.Registry("name")`
does not limit them at run time. `actor_register` and `actor_unregister` are
also not stdlib-only (`lib/caps/cap_ops.ml`, `~gated:false`), so user code can
call them directly.

The allowlist rows in `test/test_cap_check_coverage.ml` and the comment at the
IO.Registry rows of `lib/caps/cap_ops.ml` point here; the CHANGELOG's run-time
authority entry lists it as not yet covered.

What to do: give the four wrappers an `Authority.check("IO.Registry", name)` and
a `Result(_, CapError)` return (migrating callers), gate `actor_register` /
`actor_unregister`, delete the four allowlist rows, and add a
`test/cap_conformance` fixture for a refused register.

## Done (2026-12-02)

**Red step, on `origin/main` 111f583da.** A program requesting `IO.Registry` but
launched with `MARCH_GRANT='IO.Console, IO.Spawn, Actor.Introspect'` registered and
resolved a name, and a function `needs IO.Registry("mine")` registered the computed name
`"oth" ++ "er"`. Interpreted and compiled (`--opt 0`) both printed:

```
register under launch grant without IO.Registry: true
whereis: found
fn needs IO.Registry("mine") registers "other": true
```

`actor_register(spawn(Svc), "x")` called from user code passed `--check`. The JS target has
no actors (`spawn`, `actor_register` have no JS implementation), so the hole does not exist
there. The new `test/test_stdlib_only.ml` assertions, run against main's
`lib/caps/cap_ops.ml`, failed at `actor_register is refused`.

**Fix.**

- `stdlib/actor.march`: the four wrappers call `Authority.check("IO.Registry", name)`
  (`registered`: target `""`, which a name scope never admits, matching the compile-time
  rule that listing exceeds any name scope) and return `Result(Bool, CapError)`,
  `Result(Option(Pid(a)), CapError)`, `Result(List(String), CapError)`.
- `lib/caps/cap_ops.ml`: `actor_register` / `actor_unregister` are gated (stdlib-only), so
  no user call skips the check; `test/test_cap_check_coverage.ml` lost its four allowlist
  rows.
- Callers migrated with `Authority.must(...)`: 17 `test/native` fixtures,
  `test/session/stream_actor_supervised.march`, `specs/lang/types/accept/t291`, the
  `test/errors/cap_scope_violation_{1,3}` result annotations and two `test/test_compiler.ml`
  sources. `bench/actors/spawn_churn.march` discards the result (`let _ =`) and is unchanged.
- Tests: `test/cap_conformance/registry_refused` (a launch grant without `IO.Registry`
  refuses all four, named targets and `""`) and `registry_fn_scope_refused` (a function's
  name scope admits `"mine"`, refuses `"other"` and the listing, and `"other"` is never
  registered). Interpreter, JIT, compiled and REPL agree; JS is listed in `js_unsupported`
  (no actors). `test/test_stdlib_only.ml` pins the gate on both builtins.
- Docs: `specs/lang/actors.md` (example, table, raw builtins), `specs/lang/capabilities.md`
  (IO.Registry section, name-scope example), regenerated `docs/`; `docs/observe.md` and
  `docs/overload-resilience.md` examples.

**Cost** (compiled `--opt 2`, 4,000,000 register+unregister operations, best of 5, same
binary; "raw" calls the builtins directly as main's wrappers did):

| authority | raw | checked | per operation |
|---|---|---|---|
| none scoped (fast path) | 753 ms | 813 ms | +15 ns (+8%) |
| `MARCH_GRANT='…, IO.Registry("svc"), …'` | 756 ms | 1135 ms | +95 ns |

The fast path is one `cap_check_raw` returning 0 plus the `Result` box; the policy runs only
when a scope is in force.

Not changed: a computed name under a MODULE's own name scope is still refused at compile time
("the check at run time arrives with phase 4"), the conservative answer; whether to defer it to
the run-time check, as function and launch scopes are, is open with
`specs/todos/2026-11-13-name-scope-bypasses.md`.
