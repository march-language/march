# `forge lint` re-read the stdlib for every unresolved module name

**Done:** 2026-12-31.

`Typecheck_env.suggest_module_name` builds the "Did you mean" hint for an unresolved module. Since
59c23b9a6 it suggests the name a stdlib file declares, and found it by calling
`Module_registry.declared_module_of_file` on every file of the stdlib directory, on every call. That
reads and splits the whole stdlib each time.

`forge lint` checks each file without the project's other modules, so every reference to one of
them is an unresolved name. On Strata (76 library files) lint ran for many minutes; before
that commit it took under 6 seconds.

`Module_registry.stdlib_module_names` now reads the names once per stdlib directory and
`reset` drops them, like the declared-name index beside it. Suggestions are unchanged: same names,
same order, same tie-break. Lint on Strata: 6.4 s.
