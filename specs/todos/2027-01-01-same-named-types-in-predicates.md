`[P2]` A function over a type whose name another module also uses cannot be in a predicate (2027-01-01)

`CRDT.GCounter.T`, `CRDT.PNCounter.T`, `CRDT.LWWRegister.T` and `CRDT.ORSet.T` are four types
named `T` in sibling modules. A theorem that mentions `GCounter.merge(a, b)` is skipped:

    `merge` cannot be used in this refinement predicate, so the refinement is not checked: its
    parameter type `T` has the same name as a type declared in `GCounter` and `LWWRegister` and
    `ORSet` and `PNCounter`, and the checker cannot tell them apart. Rename your type.

`conflated_param_type` in `lib/refinecheck/refine_check.ml` is the check; the logic keys a sort by
the type's short name. `@[symbolic]` lemmas are not affected.

Cost today: the merge laws of the two counters are stated of `CRDT.max_merge`, the join their
`merge` functions apply to the maps inside, and only a symbolic lemma (`GCounter.pointwise_max`)
ties `GCounter.merge` to it. `PNCounter.merge` is tied by reading its two lines.

What is needed: sorts keyed by the type's full path (as reflected function symbols already are),
or the four types renamed (an API change for every user of `CRDT`).

## 2027-01-01: done for types declared inside a module

`specs/progress/2027-01-01-same-named-types-resolved.md`. The four `T`s of `CRDT`, and two user
types of one name in two modules, are told apart by the identity the typechecker resolved each
written name to. Still refused, as before: a type of the same short name at the top level of
the entry module, and a short name one of whose declarants is declared once in the standard
library (`OrderedMap.Tree` beside a user's `Tree(k, v)`): the typechecker gives those no
identity of their own to resolve by.

