# Release archives carry `forge-march`

`forge-march` is the part of forge written in March. Until now only a
`dune build` of this repository had it, so a released forge had no
`forge tree --cycles`, `forge why --explain`, `forge audit --why` or
`forge facts --rules`, and `forge check` failed on a project with a
`rules.dl`. The archives now carry it at `libexec/forge-march`.

## How it is built

`scripts/build-forge-march.sh DIST` compiles `forge/march/forge.march` with
the compiler, stdlib and runtime of the archive being packaged, using
`march --compile --opt 2 --static`. Both kinds of build job call it:

- **Linux:** inside the Alpine container, so the result is static musl like
  `march`, `forge` and `z3`. The container installs `clang` and
  `libucontext-dev` for it.
- **macOS:** `--static` means the program loads nothing outside `/usr/lib` and
  `/System`.

The todo said a static March program needed new work. It did not:
`march --compile --static` had landed since
(`2026-10-18-compile-static-flag.md`).

## How it is checked

`scripts/check-forge-march.sh DIST` makes a small project with a dependency
cycle and asks the packaged forge two questions that only `forge-march`
answers. It requires both answers, and that the program forge ran is
`DIST/libexec/forge-march`. `build.yml` runs it after `strip` on every
platform, and in bare `alpine:3.21` and `debian:stable-slim` containers.

`build.yml` runs only for nightlies and releases. So
`forge/test/test_forge_march.ml` ("a release archive's forge runs its
libexec/forge-march") runs the same script on the same layout on every pull
request, checks that it fails without the program, and starts forge through a
symlink. That last case is new behaviour: forge now follows symlinks to its
own executable before it looks for `../libexec`, as march does for z3.

## Old tags

`release.yml` can rebuild the archives of an existing tag with the current
`build.yml`. v0.10.0 and before have no `forge/march/`, so every new step is
skipped when the checkout has no `scripts/build-forge-march.sh`.

## Not covered

- `opam install forge` still installs forge alone
  (`specs/todos/2026-12-24-forge-depgraph-in-march.md`).
- The OCaml versions of the moved commands stay until opam is decided.
