# `Authority.subset` compares paths as written; `admits` compares real paths

**Filed:** 2026-12-31, found while proving `specs/progress/2026-12-31-authority-grant-laws.md`.

The law "`subset(a, b)` and `admits(a, x)` give `admits(b, x)`" is false for path scopes.
`subset` (`path_within`) compares the scope paths as text, by whole segments. `admits`
(`arg_admits`) first resolves each scope path and the target with `cap_realpath`. A scope path
that goes through a symbolic link is inside its parent as text, and outside it once resolved.

With a directory `a`, a directory `b` beside it, and `a/link -> b`, interpreted and compiled:

```
subset([IO.FileRead("…/a/link")], [IO.FileRead("…/a")])   = true
admits([IO.FileRead("…/a/link")], "IO.FileRead", "…/b/x")  = true
admits([IO.FileRead("…/a")],      "IO.FileRead", "…/b/x")  = false
```

**Where it matters.** The only run-time caller of `subset` is `launch_init`
(`stdlib/authority.march`, and its C twin in `runtime/march_authority.c`): a `MARCH_GRANT` that is
a subset of `main`'s request replaces the request as the launch authority. So
`MARCH_GRANT='IO.FileRead("/srv/app/link")'` passes the check against a `main` that requests
`IO.FileRead("/srv/app")` and then admits whatever `link` points to. The message "MARCH_GRANT
grants ..., which main does not request" is not printed.

Whoever sets `MARCH_GRANT` already decides the launch authority, so this is not an escalation by
the program. It is a grant that reads as narrower than the request and is not, when someone else
can create a link under the requested directory.

Inside a program the layers are intersected (`first_refusal` asks every layer), so a `needs` or
`restrict` scope written through a link never widens what an outer layer admits.

**Options.** (a) `launch_init` keeps the request as a second layer under the grant, so the two
are intersected like any other layers; (b) `subset` resolves both sides with `cap_realpath`
before comparing, as `admits` does; (c) document it. (a) is the smallest change and makes the
launch check hold whatever the filesystem does later.

## Fixed 2027-01-01

Option (a). When `main`'s request carries a scope, `launch_init` keeps it in force as a second
launch layer under the grant, in `stdlib/authority.march` and in its C twin
(`runtime/march_authority.c`). A check must pass both, and each resolves real paths, so a grant
through a link admits only what the request admits too. A refusal by the request names it:
`refused by the launch grant (<main's request>)`.

An unscoped request names kinds only. The grant is always within those kinds, so the second layer
could refuse nothing, and it is left out. A program without scopes pays nothing.

`subset` itself still compares paths as written. It decides only which grants are a launch error.
A grant that leads out of the request through a link is not a launch error: the program starts,
and the operations outside the request are refused.

Test: `a grant through a link stays within the request` in `test/test_authority_differential.ml`,
in the interpreter, `--jit`, a compiled binary and the JS target.
