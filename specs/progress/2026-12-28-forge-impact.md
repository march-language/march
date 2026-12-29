# `forge impact`: what an upgrade would break, before it is installed

Logged 2026-12-28.

`forge outdated` said that a newer version exists. Nothing said what it would do to the project
short of installing it.

**What landed**

- `march facts --api`: the types of the listed files' public functions (inferred ones too),
  their type definitions, a hash of each declaration's text, and every use of a function,
  constructor or type (`lib/driver/api_facts.ml`). `--diagnostics`: the check's messages as facts,
  with the declaration each is in, and no refusal. After a type error only the rows that do not
  need complete tables are printed.
- `forge/lib/cmd_impact.ml`: gets the other version (a release, a git ref, a directory), and
  collects the facts twice. `Cmd_build.lib_paths ~swap` puts the other version on the library
  path; no file of the project and no installed package changes.
- `forge/march/impact.march` (`ForgeImpact`): the comparison and the report, as Datalog rules.

**Why the compiler decides what breaks.** A comparison of signatures says what changed, not
whether a caller still fits: `(a) -> a` to `(Int) -> Int` breaks some callers only. So errors
come from a real check, and the rules join each one to the changes its function uses. The
rules also find what a check cannot: a chain of calls to code whose text changed.

**Tests.** `forge/test/test_impact.ml`: 12 generated upgrades against a plain reference and
against `forge check` with the version really installed; types, constructors, record fields,
inferred types, a stronger contract, layout-only changes, module values, impl methods, a git
dependency, and the questions with no answer.

**Limits.** Test files are not read (as in `forge facts`). The package's own dependencies stay
at their installed versions. Refinement contracts are only checked when the types fit. Two
versions of a private type with the same functions around it do not show as changed code.
