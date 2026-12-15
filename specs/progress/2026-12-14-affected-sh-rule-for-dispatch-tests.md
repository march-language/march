`[P3]` `scripts/affected.sh` has no rule for `test/test_dispatch.c` and the runtime dispatch files (2026-12-07)

A change to `runtime/march_dispatch.c/.h` or `test/test_dispatch.c` matches no rule, so the script
selects everything (the safe default, but the full run includes a refinecheck that takes over an
hour). Map them to the dispatch and HCR tests (`test_dispatch_runner`, `test_hcr_migrate_order`,
`test_reload_activate4_runner`, and the `hcr_deploy` / `hot_new_slot` scenarios) and pin the rule
in `scripts/test-affected.sh`. Related: `test/hcr_stub.so` is a dune dependency of forge's
`test_deploy_plan` and the script does not know it.


## Fixed (2026-12-14)

`test/dune`: the nine rules that run `test_dispatch_runner`, `test_hcr_migrate_order_runner`
and every `test_reload_activate4_runner` mode move from `runtest` to a new alias,
`runtest-hcr-runtime`. An `(alias (name runtest) (deps (alias runtest-hcr-runtime)))` stanza keeps
them in `dune runtest`. `scripts/affected.sh` gets three rules:
- runtime dispatch/reload/identity files: the alias, `@forge/test/runtest`, and the usual runtime
  suites and checks, with a note that the two-node `hcr_deploy` / `hot_new_slot` scenarios are
  not run.
- the three C test sources and `reload_keys.txt`: the alias.
- `hcr_stub_so.c` / `hcr_stub_long_name.h`: the alias and the forge tests (`test_deploy_plan`
  depends on `test/hcr_stub.so`).
Five new pins in `scripts/test-affected.sh` (89 cases pass; 3 fail on the old script). `dune build
--root . @test/runtest-hcr-runtime` runs and passes.
