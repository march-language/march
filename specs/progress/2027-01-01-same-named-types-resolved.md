`[P1]` Two types of one short name in two modules are two sorts in a predicate (2027-01-01)

Closes `specs/todos/2027-01-01-same-named-types-in-predicates.md` for types declared inside a
module. Part B of the CRDT laws needed it: `CRDT.GCounter.T`, `PNCounter.T`, `LWWRegister.T(a)`
and `ORSet.T(a)` are four types named `T`, and a function over one of them could not appear in a
refinement predicate ("the checker cannot tell them apart. Rename your type.").

## What was wrong

The typechecker already gives each such type an identity of its own (`Typecheck_nominal`:
`GCounter.T`, or `CRDT.GCounter.T` seen from another file) and records, for every written type
name, the identity it resolved to by lexical scope. The refinement checker kept a table from an
identity to the type's sort (`nominal_sorts`), but filled it only when every declarant of the
short name was a standard-library type WITHOUT type parameters, and read it only by the name as
written. So `Logger.Level` resolved and `T` (written inside `mod GCounter`) did not, and a name
with one declarant that takes a parameter (`LWWRegister.T(a)`) had no entry at all.

## The change (name resolution only)

`lib/refinecheck/refine_encode.ml`, `lib/refinecheck/refine_check.ml`:

1. `nominal_sorts` gets an entry for every declarant of a short name when EVERY declarant of
   that name is nested in a module and has a typechecker identity whose number of type
   parameters is the declaration's. Standard-library identities as before, and now also the
   checked program's own (`Typecheck_nominal.arity_of`). The three lookups that required "no
   type parameters" compare with the declaration's own number instead.
2. `Refine_encode.written_type_name`: a written type name is read as the identity the
   typechecker resolved it to, when that identity has an entry; otherwise as written. Used
   where a written type becomes a sort (`instance_sort_of_ty`, `nested_field_sort`,
   `smt_sort_of_field`, `is_adt_base`, `is_record_base`) and in the check that refuses a
   conflated parameter type (`conflated_param_type`).

Nothing else moved: no rule, no encoding, no new sort. A name that is not resolved this way is
refused exactly as before.

## What it does not cover

- A type at the TOP LEVEL of the entry module (`mod Main do type T = .. end`) has no module
  path of its own, so a bare `T` still names it and the library's four: refused as before, and
  in such a program the library's laws about `GCounter.T` are not usable either. (The rename
  message still says why.)
- A short name one of whose declarants has no identity (a type the standard library declares
  once, such as `OrderedMap.Tree`, beside a user's `Tree(k, v)`): refused as before.
- "A generic function cannot be named as a value in a lemma" is a different limit, met in part
  B2 (`specs/todos/2027-01-01-generic-function-as-value.md`).

## Checks

- **Refine oracle, the checker change alone** (`scripts/refine-oracle.sh baseline` with the
  compiler before the change, `monotone` with the compiler after, the same standard library,
  the tree of part A, z3 4.16.0 on PATH for both): 737 fixtures, 3,292,021 site verdicts
  (228,065 proved, 56,746 skipped, 3,007,154 trusted, 56 violated). RED 0, new proofs 0, new
  violations 0, withdrawn violations 0: no row moved. The report text (15,399 lines) is
  identical. A first run of the pair was thrown away: z3 was not on PATH for either side (165
  "Refinements were not checked" lines), so it compared nothing the solver decides.
  Not redone after the merge of the base branch, which changed two other checker files
  (`refine_reflect.ml`, `reflect_state.ml`); and the oracle was not shown to go red in this
  session.
- `pred-names` group: 33 of 33, 8 of them new (`test/test_refine_pred_names.ml`): two user
  types named `T` in two modules with different fields, each law checked against its own type;
  A's law said of B is `violated`, not proved; a value of one is a type error where the other
  is expected; a `GCounter` law is usable from a program with its lemma and not without; a
  `GCounter` lemma proves nothing about a `PNCounter`; a false law about a `GCounter` is not
  proved; a program's own `A.T` beside the library's keeps both sets of laws; a top-level `T`
  is still refused with the rename message.
- What the change buys: `stdlib/crdt.march` goes from 25 rows proved to 75 (part B).
