# test_vault_concurrency compares wall clocks, and failed on a loaded macOS runner

`test/test_vault_concurrency.c` failed in `test (macos-26, all)` on
2026-12-27, for a pull request that changed no vault code:

```
solo_median=38ms four_median=142ms serialized_median=267ms
four_median (142ms) not under half of serialized_median (267ms)
solo samples (ms): 35 38 52 52 30
four-threads samples (ms): 107 176 148 101 142
```

Four threads on a 3-core runner cannot all run at once, so the four-thread
wall time grows with the machine's load, and the bound was missed by 6%.

`test_vault_distinct_keys_scale.c` had the same fault and now times each
reader's own CPU (`CLOCK_THREAD_CPUTIME_ID`), see
`specs/progress/2026-12-13-vault-distinct-keys-scale-cpu-time.md`. The same
change needs checking here, not copying: a reader that waits on a mutex uses
little CPU, so the bound has to be measured again against the serialized
build before it can be trusted to go red.
