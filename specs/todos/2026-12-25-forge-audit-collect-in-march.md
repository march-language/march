# forge audit: collect each dependency's capabilities in March

Logged 2026-12-25.

`forge audit --why` is split in two: OCaml forge reads each dependency's
capability set and writes a facts file, and the `forge-march` program answers
(`specs/progress/2026-12-25-forge-audit-why-datalog.md`). The OCaml half
exists only because reading `needs` out of a `.march` file takes the
compiler's parser (`Cmd_audit.caps_of_dir`), and `--inferred` runs
`march caps`.

**Update 2026-12-27.** `march caps --declared DIR...` exists and `forge audit`
proper has moved (`specs/progress/2026-12-27-forge-audit-in-march.md`).
`ForgeAudit.collect` in `forge/march/audit.march` returns what OCaml
`Cmd_audit.collect` returns, in both modes. What `--why` still takes from
OCaml: the capability lattice (`Cap_lattice.hierarchy`; there is a March copy
in `stdlib/authority.march`, written by `lib/caps/emit_march_lattice.ml`) and
the check of the argument (`Cap_lattice.suggest_cap`). With those two,
`run_why` can call `collect` itself and the facts file can go.

**Wait for the toolchain floor.** Moving it today would delete nothing. A
project may pin a `march` from before `march caps --declared`; the plain audit
then falls back to the OCaml audit, but the `--why` query exists only in
March, so OCaml `collect`, the facts file and `forge-march audit-why` would
all have to stay for that case, beside the new path. Do it when forge no
longer supports toolchains without `march caps --declared`; then all three go.

Two ways to move it (the first is the one taken):

- `march caps --declared DIR` (or a `--emit-facts` mode) that prints the
  declared set, so the March program runs the compiler as OCaml forge runs
  `march caps` today. No parser in March needed.
- A parser a March program can call: the first piece of the compiler to
  self-host, or a builtin over the OCaml one in the meantime.

The first is small and also gives `forge audit` proper a way to move.

Also open from the first version:

- `--inferred` with `--why` is not run end to end by a test (it needs a
  toolchain on `PATH`).
- Grants written in a dependency's own `forge.toml` (nested grants) are not
  shown under `--why`; only the project's grant is.
