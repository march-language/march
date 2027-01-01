# selfhost parser: `@invariant(..)` before something that is not an actor

Done 2027-01-01.

The parser written in March (`selfhost/parser.march`) accepted this, and the
OCaml parser rejects it:

```march
@invariant(count >= 1)
actr Tally do
  ...
```

`actor_decl` stepped over its first token without looking at it. Every other
caller had already seen `actor` there; `invariant_actor` had not. It now uses
`expect(p, "ACTOR")`.

`forge format` runs on this parser, so it formatted such a file instead of
reporting the syntax error.

**How it was found.** `selfhost/test/test_selfhost.ml` compares the two parsers
on 3,000 damaged copies of small corpus files. The random seed is fixed, but it
picks a file by its position in the corpus, so adding any small `.march` file
under the corpus directories changes all 3,000 copies. PR #1787 added five under
`test/errors/`, and copy 2227 happened to turn `actor` into `actr` in
`test/native/hcr_schema_contracts.march`. The bug was there since the parser was
written.

**Tests.** Three `error cases` (the typo, the typo after `@[remote]`, and an
invariant before a `fn`); the first two fail without the fix. The parser and the
diagnostics also agree on 15,000 damaged copies (`MARCH_TEST_DAMAGED=15000`).
