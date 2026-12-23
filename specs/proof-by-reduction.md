# Proving closed March equations

Use `@[by_reduction]` alongside `@[lemma]` for a proposition with no free
parameters. This is useful when the expected value is independently known
and the implementation uses recursion, closures or operations outside
the symbolic solver.

```march
mod Examples do
  @[lemma]
  @[by_reduction]
  fn preserves_duplicates()
    : {Unit | Enum.map([3, 1, 3], fn x -> x * 2) == [6, 2, 6]} do () end
end
```

The theorem above says exactly what the result is for that list and
callback. It cannot establish that mapping every list preserves length.
Use an ordinary parameterized lemma for that property. The reduction rule
does not add a general reflection axiom or extend the SMT vocabulary.

## Proof rule

1. The function must be a lemma with no parameters or guard, a single
   unit body and a theorem of the form `{Unit | P}`. The checker typechecks
   the entire proposition as a March Boolean, including inactive branches.
2. The [reduction checker](../lib/refinecheck/lemma_reduce.ml) builds the
   interpreter environment with proof code erased. It evaluates the exact
   proposition using the March interpreter. This trusts interpreter and
   primitive semantics, including their floating-point behavior. It does
   not depend on callee postconditions or a finite sample of a larger
   input domain. A successful proof does not verify another backend.
3. Only a normal form of `true` proves the proposition. False, exhaustion
   of the reduction budget, non-returning calls, interpreter errors,
   unsupported builtins, foreign calls and attempted effects fail the
   proof. The guard applies inside callbacks as well. An unvisited
   branch gives no conclusion about what would happen on that branch.
4. Successful proofs follow the standard admission, erasure and stdlib
   manifest paths. As with other cached proofs, rebuild the compiler and
   regenerate the manifest after changing primitive or checker semantics.

## Rechecking

```sh
dune build bin/main.exe stdlib/value_laws.march stdlib/lemmas.verified
_build/default/bin/main.exe --check --stdlib-source stdlib/value_laws.march
scripts/gen-lemma-manifest.sh --check
python3 scripts/stdlib-law-coverage.py --minimum 50
```

The [value equations](../stdlib/value_laws.march) use many of the public
documentation examples as independently supplied expected results. Closed
reductions contribute zero to [general coverage](proof-by-symbolic-evaluation.md).
A function with a qualifying parameterized proof counts once, regardless of
its closed proofs. Operation specifications and runtime tests contribute zero.
