# Module reorder: false edge to a root module named like the namespace (2026-12-02)

## Symptom

forgepm's `forge test` build failed after `Config` was renamed to `Forgepm.Config`:
`Forgepm.Accounts.User.reject` hit `expected Result((), …) but got Result({ email, username }, …)`
at its call to the unannotated `Forgepm.Repo.transaction`. `forge build` was clean. forgepm
worked around it by annotating `transaction`.

## Cause

`lib/typecheck/typecheck_reorder.ml`, `module_refs_in_decls` recorded every dotted prefix of a
qualified reference, and `dependency_order_dmod_run` intersected that with the sibling-module
names. `Forgepm.Config.db_host` therefore yielded `Forgepm.Config` and `Forgepm`. In a test build
the root module `Forgepm` (`lib/forgepm.march`) is one of the siblings (in `forge build` it is the
entry, so the prefix fell out of the intersection). `Forgepm` imports the router and so reaches
every caller of `transaction`: the DFS went `Forgepm.Repo → Forgepm → … → callers`, with
`Forgepm.Repo` already marked visited, and emitted the callers first. They unified against
`transaction`'s pass-1 placeholder and the first one fixed its result type. The edge is soft,
so `satisfies_hard_deps` accepted the order and the Kahn fallback never ran. Before the rename the
call was `Config.db_host()`, which has no `Forgepm.` prefix.

`MARCH_DEBUG_ORDER=1` showed `visit Forgepm.Repo deps=[Connection,Db,Forgepm,Forgepm.Config]`.

## Fix

`module_refs_in_decls ?within` takes the sibling names; with it, each reference records only its
longest prefix that is a sibling, i.e. the module that owns the name. `Ns.Helper.define` still
depends on `Ns.Helper` (the case the every-prefix rule was added for); a name in a module nested
inside the root, with no sibling of its own, still depends on the root.

## Tests

`test_tc_namespace_root_module_no_prefix_edge` (test/test_compiler.ml, typecheck suite): fails
without the fix, passes with it. A five-module `forge new --lib` repro (root module, `Repo`
calling `Root.Config.port()`, two callers at different result types, one test file) now orders
`Config, Repo, User, Session, Root` and checks clean under `march --check --test`.
