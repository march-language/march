`[Fixed 2026-12-21]` A call to an unadmitted lemma names the missing theorem

Found 2026-11-06 (progress `2026-11-06-session-theory-c3-c5`). What is left of the "two
lemma-checker `let` quirks" item; both quirks are fixed
(`specs/progress/2026-12-16-lemma-checker-let-quirks.md`).

After the proof gate finishes, a checked call to a well-formed lemma whose theorem was
withheld emits `lemma_unproved_call` at the call site and identifies the lemma. The
existing diagnostic for an admitted lemma whose precondition fails still names the
precondition. An eligible induction hypothesis still supplies the theorem at its
recursive call.

The regression checks that the refuted lemma contributes no fact and produces a single
call-site warning. Adding the hypothesis admits the same lemma and proves the caller's
precondition without that warning. [Regression](../../test/test_refine_lemma.ml).
