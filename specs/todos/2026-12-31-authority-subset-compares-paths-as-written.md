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
