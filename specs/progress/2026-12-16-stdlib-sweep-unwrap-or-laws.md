# The `unwrap_or` laws prove when `Option` / `Result` are checked as their own entry: already fixed

Item 8 of `specs/todos/2026-11-15-refine-checker-gaps-from-stdlib-laws.md`: in the
`reflect-stdlib-sweep` check of `stdlib/option.march` and `stdlib/result.march`,
`unwrap_or(opt, d) == d` was unchecked ("`unwrap_or` is not a measure or known
predicate"), while another run of the same file reported the lemma proved.

Checked 2026-12-16 on main (`e591fe34`): it no longer reproduces.
`march --check --stdlib-source --refine-report-sites=all stdlib/option.march` reports 13
rows for the file, all `proved`, among them `unwrap_or_none` and `unwrap_or_some`
(`uses: unwrap_or`); `stdlib/result.march` reports 5, all `proved`, among them
`unwrap_or_ok` and `unwrap_or_err`. No row is a skip.

The cause was the same as part 1 of the `List` `cap verified` todo: as the entry, the
module's `unwrap_or` sits at the top level beside the Prelude's, and the resolver did not
prefer the entry's own. Commit `8058cac8` (2026-12-15, "Resolve stdlib entry names in
refinement proofs") fixed it and added the test `clash_fn_stdlib_entry`
(`test/test_refine_lemma.ml`). That also explains the disagreement between the two runs
the todo asked about: only the run with `--stdlib-source` puts the module at the top level.
No new test here.
