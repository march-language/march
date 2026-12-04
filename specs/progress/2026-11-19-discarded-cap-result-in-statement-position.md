# A discarded `Result(_, CapError)` in statement position is never reported (2026-11-19)

Found by the ocap phase 4 PR B final review (Important 2). `cap_result_unhandled`
fires only where a `T` is required. A capability operation's `Result(_, CapError)`
written as a statement, or returned from `main`, is dropped without a word, so a
refusal is silent:

```march
mod Srv do
  needs IO.Console, IO.NetListen
  fn main() do
    HttpServer.new(18592) |> HttpServer.plug(app) |> HttpServer.listen()
    println("after")
  end
end
```

Under `MARCH_GRANT=IO.Console` this passes `--check`, prints `after` and exits 0.
The same holds for a bare `HttpServer.bind_host("127.0.0.1")` statement and for
`File.write(...)` and friends. It predates phase 4, but `listen` and `bind_host`
used to return `()`, so every existing server program keeps compiling unchanged and
loses its only failure signal (the repo's own callers were migrated to
`Authority.must(...)` by hand; the CHANGELOG entry tells users to do the same).

What to do: report a `Result(_, CapError)` whose value is discarded (a non-final
block expression, `let _ = ...`, or `main`'s result) as a warning with the
`Authority.must(...)` / `Authority.ignore(...)` fix, following the same position
rules `cap_result_unhandled` already uses. Decide whether `let _ = op` (an explicit
discard) stays silent. Check the stdlib and corpus for statement-position checked
operations before turning it on, and add `test/errors` cases.

## Decision (2026-11-23, owner)

`let _ = <Result(_, CapError)>` stays silent for now. Warn only on a bare non-final statement
and on `main`'s result. Revisit after 1.0.

## Done (2026-12-04)

The warning `cap_result_discarded` (`lib/typecheck/typecheck.ml`, the
`cap_result_discarded` band before `cap_scrutinee`). It fires on a non-final
block expression and on `main`'s result whose type is `Result(_, CapError)`,
and offers `Authority.must(...)` as a machine-applicable fix when the discarded
expression is a call (a whole `if`/`match`/`restrict` gets the hint only).
`let _ = op` stays silent, per the decision above.

**Console output is exempt.** A literal reading ("any statement of type
`Result(_, CapError)`") would flag every `println` on its own line and every
helper that ends in one, which the language reference documents as the way to
print. So the check looks at where the result comes from: the leaves of the
expression (a block's last expression, every `if`/`match`/`cond` arm, a
`restrict`/`mock` body). A leaf is quiet when it is a console operation
(`println`, `IO.puts`, `IO.write`, `IO.warn` and their builtins), a diverging
call (`panic`, `todo`, `unreachable`), `Ok(...)`, or a call through a local or
module-level binding (a closure whose body is out of sight). A call of a
function defined in this check is judged by that function's own leaves once
every body is inferred (a generic function, whose own result is not a
capability result, is quiet: the result came from an argument). Anything else
warns, including every seeded stdlib function that is not a console operation.

**Cost.** No extra AST pass: `infer_block` records each statement site and each
block tail's leaves as it infers them, `check_fn` records each function's body
leaves, and `report_cap_result_discards` judges the sites once after the module
run (`check_module_core`). The leaf walk descends only the tail of an
expression, and only when its type is already a capability result.

**Why `Authority.must` and not `let _ =`.** The 0.9.0 release notes (the
`HttpServer.listen` / `bind_host` and registry entries) tell programs to write
`Authority.must(...)`, and the repo's own callers were migrated to it; it keeps
the behaviour of a program that ran with the authority it needed and makes a
refusal loud. `let _ =` would keep the refusal silent, the thing being warned
about.

**The repo sweep.** Every tracked `.march` file (outside `test/errors` and the
generated browser assets) was checked; 72 files hit before the exemptions above
were refined, 61 after. `forge fix --only cap_result_discarded` applied 185
`Authority.must` wraps (mostly `Process.exit`, `Process.set_env`,
`System.exit`, `Signal.watch`, `Topology.drain_on_signal`, `File.write`); the
`main`s ending in a `match` whose arms exit were wrapped by hand
(`Authority.must(match ... end)`). `stdlib/topology.march`'s SIGHUP watcher is
an explicit `let _ =`: a node placed under an authority without `IO.Signal`
keeps working. `specs/lang/types/reject/t304_http_handler_captures_ring_buf.march`
is left as is (a reject fixture for another error); its twin
`test/errors/linear_captured_6` now also shows the warning.

Known limits: a block-local `fn` (`ELetFn`) called as a statement is judged as
an unknown call; a callback's result returned through a higher-order helper is
not followed; `cap_result_unhandled`'s `()` fix for a non-console unit
operation (`HttpServer.listen` as a `: ()` function's last line) leaves a
statement this warning then reports.
