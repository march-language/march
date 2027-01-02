# A use of `App.Config` was taken for a use of the module `App`

**Symptom.** forgepm did not build on main: `forge build` refused `import Forge.Migrate` in
`forgepm.march`, the program itself, as `entry_module_reference`.

**Cause.** `forge build` runs `march check` on all of a project's files. There each file with a `main` is
the entry of the modules it reaches (`lib/typecheck/typecheck_entry.ml`). `Forge.Migrate` is a forge task
with a `main`, and it uses `Forgepm.Migrations`. The walk asked for every dotted prefix of a name, so that
was a use of `Forgepm` as well, the module of `forgepm.march`. `Forgepm` then counted as a module that the
task loads, and its import of the task as a reference to the entry. Checking or running the task's file
alone failed the same way.

**Fix.** A name is a use of the module with its longest dotted prefix, among the loaded ones:
`module_refs_in_decls ~within`, which the checking order already uses for the same reason.

**Tests.** `test/entry_module/accept/dotted_sibling`, in every mode of `run.sh`, and once as `forge check`
calls it (all files, full paths). It was refused before the fix.
