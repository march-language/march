`[P3]` **A phantom `Mod.Sibling.f` binding exists or not depending on module order**

Found by `MARCH_TYPECHECK_LAYERS=verify` on forgepm while building the dependency typecheck
layer (`specs/features/typecheck-layer.md`).

When a module `Mod` has a public type named like a sibling module `Sibling`, checking `Mod`
re-exports `Sibling`'s functions under `Mod.Sibling.f`. If `Mod` is checked before `Sibling`,
those keys hold `Sibling`'s pass-1 placeholders, and `close_dep_group` step 3
(`lib/typecheck/typecheck.ml`) drops them as stale. If `Sibling` is checked first, the keys hold
real schemes and stay. On forgepm, bastion's top-level `Auth` and `RateLimit` modules and
conduit's `Conduit` module give 16 such keys (`Conduit.Auth.authenticated`, ...), present in
one module order and absent in another.

Effect today: a program that writes `Conduit.Auth.authenticated(...)`, a function that does not
exist, typechecks or not depending on the order the module graph happens to give. `march check`
and `march --compile` of one project can already order those two modules differently.

The layer does not make this worse: it keeps the whole-program relative order of the dependency
modules, and the order is in the layer key.

Fix: do not create the `Mod.Sibling.f` re-export for a type named like a sibling module (the
type's constructors are what `Mod.Type.Ctor` is for), or drop such keys in `close_dep_group`
whether or not they still hold a placeholder. Needs the types oracle and a fixture under
`test/typecheck_order/`.
