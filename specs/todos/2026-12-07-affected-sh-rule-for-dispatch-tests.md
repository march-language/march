`[P3]` `scripts/affected.sh` has no rule for `test/test_dispatch.c` and the runtime dispatch files (2026-12-07)

A change to `runtime/march_dispatch.c/.h` or `test/test_dispatch.c` matches no rule, so the script
selects everything (the safe default, but the full run includes a refinecheck that takes over an
hour). Map them to the dispatch and HCR tests (`test_dispatch_runner`, `test_hcr_migrate_order`,
`test_reload_activate4_runner`, and the `hcr_deploy` / `hot_new_slot` scenarios) and pin the rule
in `scripts/test-affected.sh`. Related: `test/hcr_stub.so` is a dune dependency of forge's
`test_deploy_plan` and the script does not know it.
