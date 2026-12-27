# forge audit runs in March

Done 2026-12-27. Filed 2026-12-24 as "`forge audit` needs a way to read
`needs` from March source".

`forge audit`, `--record`, `--inferred` and `--allow-unanalyzable` are now
`forge/march/audit.march` (`ForgeAudit`), run through the `forge-march`
program. The OCaml code (`forge/lib/cmd_audit.ml`) stays as the fallback.

## What blocked it, and the way round

Two parts of the audit take the compiler's parser, and a March program has
none:

- `caps_of_dir` parses every `.march` file a dependency ships and collects
  its `needs` (nested modules, scopes; a file that does not parse gives
  nothing). A scanner for the word `needs` would not be the same command.
- `grant_entry_covered` parses grant entries as `needs` syntax and compares
  them as scopes (`Capture_set.scope_covers`).

Both moved, unchanged, into `lib/caps/declared_caps.ml`, and the compiler
prints their answers:

    march caps --declared DIR...
    march caps --grant-diff [--old ENTRY]... [--new ENTRY]...

Parse only: no stdlib load, about 40 ms. OCaml forge calls the same module
directly, so the two forges cannot disagree on these two answers.
`audit.march` runs `--declared` once for all dependencies and `--grant-diff`
only when a recorded grant and the current one differ as text.

## A toolchain that cannot answer

The declared mode of the OCaml audit needs no `march`. The March one does,
and a project may pin a toolchain from before these forms. So the program
probes first (`march caps --declared` with no directory must print
`declared-caps 1`). If it does not, the program prints nothing and exits 3,
and forge runs the OCaml audit. `FORGE_MARCH_TRACE=1` shows which ran.

## What is shared

- `.forge/audit-cache`: the same key (MD5 over the same bytes) and the same
  file format, so an analysis cached by one forge is a hit for the other.
- `forge.caps.lock`: written byte for byte the same (`%S` for names and
  capabilities, a TOML string for grant entries).

## Test

`forge/test/test_audit_march.ml`, five cases. Each command runs twice on
fresh copies of a generated project at the same path, with
`FORGE_MARCH_BIN=off` and handed to the program; stdout, stderr, the exit
status and `forge.caps.lock` must be equal.

1. 160 generated scenarios in declared mode. The test requires minimum
   counts of each kind of outcome (asks for more, asks for less, new and
   removed dependencies, grants widened, narrowed, removed and added, nested
   grants, not installed, baselines that cannot be read or recorded).
2. A grant rewritten inside a recorded one is no change; a wider one fails.
   Comparing as text would get the first wrong, so this shows the program
   asked the compiler.
3. Three packages grant the same dependency: listed by the granting
   package's name, whatever order the walk met them in.
4. A `march` without the two forms, and no `march` at all: the program hands
   the audit back and forge prints what the OCaml code prints.
5. Inferred mode on a two-package project: fresh, unchanged, the baseline of
   the other mode, a dependency that does not typecheck, and
   `--record --allow-unanalyzable` keeping its recorded set.

The March side was broken on purpose five ways (grants compared as text,
removed dependencies dropped, a removed grant not an escalation, no hand-back
to OCaml, nested grants sorted the wrong way). Each turned a case red. The
last did not at first: no generated project had two packages granting one
dependency, so case 3 was added for it.

## Not moved

- The collecting half of `forge audit --why`
  (`specs/todos/2026-12-25-forge-audit-collect-in-march.md`).
- `gate_dependency_change` and its callers (`forge add`, `forge deps`,
  `forge outdated`): they need the registry client and `forge.lock` diffs.
- `--laws` and `--release`, separate commands in all but name.
