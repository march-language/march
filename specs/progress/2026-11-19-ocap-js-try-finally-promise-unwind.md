# JS `try_finally` around a promise does not restore the authority slot (2026-11-19)

Found by the ocap phase 4 Task 10b review. On `--target js`, a `try_finally`
whose body returns a promise restores the authority slot when the synchronous
part returns, not when the promise settles, so a rejection after an `await`
runs its handler under whatever authority is current then. Async thunks are not
supported in `try_finally` today, so no program reaches it yet.

What to do: when async thunks are supported, restore in the promise's
`finally`, and add a `test/cap_conformance` JS fixture.

## Fixed 2026-12-02

The premise "no program reaches it yet" was wrong: an action that calls a
`blocking` JS extern is an async closure, and `try_finally` accepted it. On main
`test/native/js_cap_try_finally_async.march` printed, under node:

- `narrow`'s action after its `await`: `allowed /etc/hosts` (the frame had
  restored to the launch authority before the action resumed);
- `narrow_wide` after running a wider captured function value: `allowed
  /etc/hosts` (the value's `cap_enter` was still installed: its wrapper
  returned the promise, restored, and resumed later under the wide slot);
- every number a `[object Promise]`, and the action's output interleaved after
  the caller's.

Fix, in two halves:

- `lib/tir/js_emit.ml`: a `try_finally` whose action is a known async closure
  (`async_clos_of`: a local whose value-tail allocation names an async fn, or
  a reference to an async fn) is emitted as `(await ...)`, on both the builtin
  path and the runtime `try_finally` wrapper's closure call. The enclosing fn is
  already async (it references the async fn), and an IIFE around it becomes an
  async one. Synchronous `try_finally` and every synchronous program are emitted
  exactly as before.
- `runtime/march_runtime.mjs`: on the promise path, `march_try_finally` puts the
  slot back to the authority it was entered under when the promise settles
  (fulfilled or rejected), then runs the cleanup; not when the promise is
  returned, so the action's code after its `await` keeps its own authority.

Regression test: `test/native/js_cap_try_finally_async.march` (dune rule
`js_cap_try_finally_async.out`, run under node). It is not a
`test/cap_conformance` fixture, as this todo first suggested: those run on every
backend, and an async extern exists only on JS.

What it does not cover: an async closure that reaches `try_finally` through a
parameter of a function that is not itself async is still not awaited. That is
the general first-class async gap on the JS target (`f._0(f, x)` on an async
closure returns a promise, authority or not), and the value is wrong there as
well. The rejection-path restore cannot be observed today, because every lambda
captures its authority and its cleanup re-enters it. It mirrors the synchronous
catch path.
