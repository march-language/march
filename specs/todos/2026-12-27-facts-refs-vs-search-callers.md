# Compare `march facts`' `refs` with `forge search --callers`

Both say who names a function, from different code: `refs` from the typechecker's reference table
(`lib/typecheck/typecheck_facts.ml`), `--callers` from the search index's resolver. Nothing checks that they
agree. A test that asks both about every function of a generated project would show where one misses a use.
