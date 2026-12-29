`[P3]` Dependency functions nothing reaches are still lowered (2026-12-28)

Lazy lowering defers stdlib functions only. On forgepm 5,410 functions are lowered and the pre-mono
prune keeps 4,003 of them. The other 1,400 are functions of forgepm's dependencies (and its own) that
nothing reaches. By their share of the functions lowered they cost about 0.1 s in lowering, and something in the passes
before the prune; neither was measured on its own.

What stands in the way: every non-stdlib function is a root of the demand walk today, so that a
construct the compiled backend does not support is reported even in a function nothing calls. Deferring
a dependency's functions would lose that report for the dependency's own dead code. Decide first
whether that report is wanted from an application's build. A granted package's functions must also stay
eager, or `Auth_rt.grants`' reasoning has to change (`Auth_rt.minted_callees`).
