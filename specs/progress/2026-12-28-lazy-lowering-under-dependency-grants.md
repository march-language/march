# Lazy stdlib lowering works with dependency grants

Lazy lowering (`specs/progress/2026-11-26-lazy-stdlib-lowering.md`) lowers only the stdlib bodies a
program reaches. It was off for any build with dependency grants, and `forge build` passes grants for
every project whose `forge.toml` grants a dependency something. So forgepm lowered all 9,581
functions, of which the prune kept 4,003. It now lowers 5,410; the rest of the difference is its
dependencies' unreached functions, which are always lowered.

Why it is safe, in `Auth_rt.minted_callees`'s comment: the grant passes rewrite only a granted
package's functions, which are never deferred (`Lower_state.in_granted_package`), and the facts they
ask about those follow direct calls, along which the demand walk has lowered everything. The names
those passes add are declared in `minted_callees`; a missing one stops the build at the prune's
tripwire, naming the function.

`march check` shares the gate, so its lowering is lazy too.

Test: `test/test_dep_grants.ml`, "lazy and eager lowering emit the same program": six grant programs,
IR byte-identical both ways, and lazy lowering must have engaged. Red when the grant names are taken
out of `minted_callees`.

Not done: host-scoped network capabilities and test-build mocking still turn lazy lowering off.
