# forge in March: forge runs the March program for `forge tree` and `forge why`

The third step of moving forge to March. After
`2026-12-24-forge-march-tree-why-program.md` the two commands existed in March
but forge did not use them. Now it does.

## What changed

- `forge/bin/dune`: a rule compiles `forge/march/forge.march` with the
  just-built `march` to `forge/bin/forge-march`, next to the forge executable.
  `--opt 2`, private `HOME`, off on Windows. A bare `dune build` builds it;
  `dune build forge/bin/main.exe` alone does not.
- `forge/lib/march_program.ml`: finds the program (`FORGE_MARCH_BIN`, then
  next to the forge executable, then `../libexec`), runs it, and exits with
  its status. `FORGE_MARCH_BIN=off` and "not found" both run the OCaml code.
  `FORGE_MARCH_TRACE=1` says which program runs.
- `forge/bin/main.ml`: `tree` and `why` call it. forge still parses the
  command line; the program gets `tree [--cycles]` or
  `why [--explain] -- NAME`.
- Unknown-key warnings are ported (`ForgeProject.warnings`, with the key
  tables of `Project.known_keys_of_section`). The commands print each once
  per file, as OCaml forge does.
- `Project.warned_paths` and the `FORGE_MARCH_WARNED` variable: forge loads
  the project's manifest before it reaches a command and prints its warnings
  then. Without this the March program printed them a second time. The
  handover test found that on its first run.

## Checks (`forge/test/test_forge_march.ml`)

- The transcript has a `warns:` line per unknown key; three manifests were
  added for the key tables, repeated section names and a rejected manifest.
- The projects on disk gained unknown keys in the root, in installed
  dependencies, in a rejected manifest, and one manifest reached under two
  names.
- A new case, "forge hands tree and why to the March program": every command
  line of the program comparison plus ten more (`--offline` in two positions,
  options after the package, `--` forms, wrong usage) must give the same
  output, status and stderr with the March program as with
  `FORGE_MARCH_BIN=off`. A stand-in script checks the exact arguments and
  `FORGE_OFFLINE` forge passes and that status 7 comes back as 7. With
  nothing set, the trace line must name the program dune built.
- Five deliberate breaks of the new March code each fail the test (a warning
  repeated per load, already-warned files warned again, `grant` missing from
  the known keys, a section checked once per header, no `--`).

## Not done

Releases and `opam install` do not ship `forge-march`, so they keep running
the OCaml code. See `specs/todos/2026-12-24-forge-depgraph-in-march.md`.
