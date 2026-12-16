# The own-file rule applies to a `--stdlib-source` entry: already fixed, todo trimmed

Part 1 of `specs/todos/2026-11-07-stdlib-list-cap-verified.md`: with
`march --check --stdlib-source stdlib/list.march`, `List`'s declarations sit at the top
level beside `Prelude.reverse`, and the termination graph refused to choose, because
`Refine_term`'s `own_file_decl` skipped every stdlib file and `--stdlib-source` registers
the entry as one. Four lemmas were `invalid_lemma` and several `lemma_unproved`.

Checked 2026-12-16 on main (`e591fe34`): it no longer reproduces. Commit `8058cac8`
(2026-12-15, "Resolve stdlib entry names in refinement proofs") hands the entry file to
the graph builder (`entry_file`) and `own_file_decl` now exempts only stdlib files that
are NOT the entry. `march --check --stdlib-source stdlib/list.march` exits 0 with no
`invalid_lemma` and no `lemma_unproved`; the one diagnostic left about `cap verified` is
the `cap_needs` hint for `par_map`'s `task_spawn` (part 2 of the todo, a decision, still
open). That commit's test `clash_fn_stdlib_entry` (`test/test_refine_lemma.ml`) pins the
rule, so no new test was added here.

The todo keeps part 2 and its "done when" list (declare `cap verified`, sweep list, CI
skip ceiling).
