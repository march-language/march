# A lemma's manifest digest no longer covers `impl Hash`

**Done 2027-01-01.** Item 13 of `specs/todos/2026-12-30-lemmas-over-functions-limits.md`.

## The problem

`stdlib/lemmas.verified` admits a stdlib lemma without proving it again when the lemma's
digest matches. The digest covers every source file the lemma's calls can reach. A call of
`hash` is an interface dispatch, so it reached every `impl Hash` in the program, including
the program's own (`derive Hash` counts). A program with its own `Hash` impl therefore
missed the manifest for every lemma that reaches `hash`, and proved those lemmas again.
After the `Map` invariant work that was about 300 lemmas, and about 50 of them ran out of
fuel or budget there, so calling one of them from such a program gave no fact.

## The fix

The logic reads `hash` as an unknown function (`Refine_reflect.hash_ops`,
`Reflect_state.hash_sym`): no impl's body can change a proof. The digest
(`lib/refinecheck/refine_check.ml`, the manifest block) now skips the edges of a `hash`
call that dispatches to impls. A `hash` that resolves to a function is an ordinary edge and
stays in the digest. 307 of 4179 manifest rows changed.

## Measured (`--check --refine-report`, before and after, old and new manifest)

| program | proved | trusted | skipped | time |
|---|---|---|---|---|
| `test/native/hash_containers.march` before | 593 | 3864 | 130 | 34 s |
| the same, after | 277 | 4170 | 79 | 13 s |
| `stdlib/iolist.march` as the entry, before | 610 | 3840 | 260 | |
| the same, after | 326 | 4124 | 76 | |

79 and 76 are what `main` and a program with no `Hash` impl give. The `iolist` case moved
too: with `IOList.hash` in the entry module the graph marks `Map`'s `hash` call ambiguous
and does not reflect `Map.key_hash` there, so the laws that name it were skipped. They are
now admitted from the manifest. That is sound: a function named `hash` in another module
does not capture `Map`'s call at run time (checked with a program whose own `hash` prints a
line: `Map.insert` and `Map.get` never print it).

## Test

`stdlib_lemma_manifest: a program's own Hash impl keeps the Map laws admitted`
(`test/test_refine_stdlib_list.ml`). It fails on the compiler before this change
(`key_hash_range is not admitted from the manifest`).
