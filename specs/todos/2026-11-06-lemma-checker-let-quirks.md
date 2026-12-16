`[P3]` A lemma path that fails because a callee lemma was never admitted says so nowhere

Found 2026-11-06 (progress `2026-11-06-session-theory-c3-c5`). What is left of the "two
lemma-checker `let` quirks" item; both quirks are fixed
(`specs/progress/2026-12-16-lemma-checker-let-quirks.md`).

A lemma path that fails because a CALLEE lemma was never admitted reports `reflect-fuel` /
`opaque-application` at the call, which points at unfolding. The gate bug fixed in that
progress entry was found only by instrumenting the gate; a hint that says "calls to
`compose_msg` give no facts: it is not admitted" at the call would have named it.
