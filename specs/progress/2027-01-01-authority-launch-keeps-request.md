# A launch grant written through a symbolic link stays inside `main`'s request

**Done:** 2027-01-01. Was `specs/todos/2026-12-31-authority-subset-compares-paths-as-written.md`
(found while proving `specs/progress/2026-12-31-authority-grant-laws.md`).

## The bug

`Authority.subset` compares scope paths as written. `Authority.admits` compares the paths the
filesystem reaches (`cap_realpath`). `launch_init` accepted a `MARCH_GRANT` that is a subset of
`main`'s request and then installed the grant alone. So a grant written through a symbolic link
passed the launch check as narrower than the request and then admitted what the link points to.

With a directory `a`, a directory `b` beside it, and `a/link -> b`:

```
main requests  IO.FileRead("…/a")
MARCH_GRANT    IO.FileRead("…/a/link")     accepted: inside the request as written
check IO.FileRead "…/b/x"                  admitted; main never requested it
```

Whoever sets `MARCH_GRANT` already decides the launch authority, so the program could not
escalate by itself. The hole was for someone else who can create a link under the requested
directory.

## The fix

`launch_init` keeps `main`'s request as a second launch layer under the grant
(`[Layer(ByLaunch, grant, g), Layer(ByLaunch, request, req)]`). The layered check asks every
layer, so an operation needs both, each compared on real paths. This is option (a) of the todo.
It holds whatever the filesystem does later, and it needs no change to `subset`.

- `stdlib/authority.march` `launch_init`, and its C twin `march_cap_rt_launch_init` in
  `runtime/march_authority.c`, which is what a native or JIT program runs.
- The launch check itself is unchanged, and so is its message: a grant that is not inside the
  request as written still exits with `march: MARCH_GRANT grants ..., which main does not request`.
- A request with no scope (every entry is a bare capability) adds no second layer. Such a request
  has no path, host or name to compare, and `subset` of it decides on the capability lattice
  alone, where the launch check and the run-time check agree (`kind_chain_monotone`). This keeps
  one layer for the common case of narrowing an unscoped program. New helper `all_unscoped`.
- A refusal by the request layer reads `refused by the launch grant (<main's request>)`: both
  layers carry the limit `ByLaunch`, and the text is the layer's own.

**Does it close the hole?** A path is now admitted only if its real path is under the real path
of a grant entry and under the real path of a request entry. Whatever links the grant goes
through, the second test is the one a launch without a grant runs.

## Tests

- `test/test_authority_differential.ml`, "a grant through a symbolic link stays inside main's
  request": the layout above, built under each mode's fresh directory, run interpreted, through
  the JIT, compiled and as JavaScript. Under the grant, `…/b/x` and `…/a/link/x` are refused by
  the request layer, and `…/a/f` by the grant. Before the fix the first two were admitted.
- `test/cap_conformance/grant_keeps_scoped_request.march`: a narrower grant over a scoped
  request, in all five runtimes (no link: the corpus has fixed paths).
- Three expectations moved on purpose, because they print the number of layers: a frame over a
  grant over a scoped request is 3 layers (was 2), and `cap_layers()` under `MARCH_GRANT` with a
  scoped request is 2 (was 1), in `test_launch`, `test_entry_order` and `test_grant_flag`.
- `authority` suite: 79 tests pass. `cap_conformance`: 500 tests pass.

## Cost

Compiled with `--opt 2`, median of nine runs on an idle four-core container. "Native" is the C
twin; "March policy" is the same program with a type named like one of `Authority`'s, which makes
a native program run the March code.

| Program | Launch | Before | After |
|---|---|---|---|
| 1,000,000 `Authority.check("IO.Console", ..)` under a frame, native | no grant | 0.094 s | 0.094 s |
| the same | grant over the scoped request | 0.089 s | 0.104 s |
| 200,000 `Authority.check("IO.FileRead", path)`, native | no grant | 0.190 s | 0.190 s |
| the same | grant over the scoped request | 0.189 s | 0.364 s |
| 1,000,000 console checks, March policy | no grant | 0.330 s | 0.310 s |
| the same | grant over the scoped request | 0.337 s | 0.481 s |
| 200,000 path checks, March policy | no grant | 0.441 s | 0.442 s |
| the same | grant over the scoped request | 0.413 s | 0.813 s |

With no grant, or a grant over an unscoped request, nothing changes. With a grant over a scoped
request every check walks one more layer: about 15 ns more for a check that names no path, and
about 0.9 µs more for a path check (0.95 µs to 1.8 µs natively), because each layer resolves the
target again. Resolving the target once per check instead of once per layer would take most of
that back, for every program with more than one path layer:
`specs/todos/2027-01-01-authority-resolve-target-once-per-check.md`.
