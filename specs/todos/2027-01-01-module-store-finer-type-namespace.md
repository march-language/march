`[P3]` **Adding a type or a module rechecks every module**

`specs/features/typecheck-module-store.md`, "When a stored result is used". Types, constructors, records,
interfaces and impls share one namespace across the project, so one hash covers them all, with the list
of modules. In forgepm's history 21 modules were added in 30 commits, and 5 of 20 larger commits changed
a type (`specs/plans/audits/2026-12-29-interface-cutoff.md`).

A finer rule: recheck a module only if it mentions a name that changed. Records need care, since a module
can expand a record it never names. The dependency layer has the same problem
(`specs/todos/2026-12-26-typecheck-layer-misses-on-project-type-names.md`) and misses first, so both have
to change for a type edit to be fast.
