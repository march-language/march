`[P2]` A recursive record field loses which record it means

A record field that mentions the record's own type stops unfolding at a nominal `TCon` with the
bare name, so a later field access looks the name up in the flat type namespace again. Two
programs fail the typecheck for it.

Another type of the same name at the referrer:

```march
mod Main do
  mod T do
    type Node = { next : Option(Node), v : Int }
    fn leaf() : Node do
      { next: None, v: 3 }
    end
  end
  type Node = { name : String }
  fn v_of(n : T.Node) : Int do
    match n.next do
      Some(m) -> m.v        -- This record does not have a field called `v`.
      None -> n.v
    end
  end
end
```

A variant of the same name elsewhere:

```march
mod Main do
  mod Geo do
    type Kind = Round | Square
  end
  type Kind = { label : String, up : Option(Kind) }
  fn top(k : Kind) : String do
    match k.up do
      Some(p) -> p.label    -- `p` has type `Kind`, which is not a record.
      None -> k.label
    end
  end
end
```

Both failed before the 2026-11-30 record fixes (the second with a different message) and still
fail after them (checked with the compiler built from `f5aa55ad8` and with the fixed one).

Where to look: the `expanding_records` arm of `surface_ty` in `lib/typecheck/typecheck_unify.ml`
returns `TCon (canon_name, args)`, and `expand_record` in the same file refuses a name that also
names a variant. Records have no nominal identity (`lib/typecheck/typecheck_nominal.ml` covers
variant types only), which a full fix probably needs.

## Investigation (2026-12-12, not fixed)

Both programs still fail on `1674c370a` (the nested-module record fix does not touch them).
What the mechanism is, precisely:

- When `surface_ty` expands a record and meets the record's own name again, it stops at
  `TCon (canon_name, args)` (`typecheck_unify.ml`, the `expanding_records` arm).
  `canon_name` is the BARE name: `canon_type_name` strips `T.` from `T.Node` because March
  has one flat type namespace. The `TCon` therefore carries no record identity; whoever
  later expands it (`expand_record`, on a field access or a `TCon`/`TRecord` unify) looks
  the bare name up in THAT scope's `env.records`.
- Program 1: in `Main`, `T.Node`'s self-reference becomes `TCon "Node"`, which `Main`'s
  own `Node = { name }` answers. Returning the qualified `name.txt` (`T.Node`) from the
  guard instead fixes this program alone, but not the general case: a value built inside
  `T` (`T.leaf()`, `T.two()`) carries the self-reference expanded INSIDE `T`, where the
  bare `Node` is right, so its exported type still holds `TCon "Node"`; `T.two().next`
  then fails the same way in `Main`, and `TCon "T.Node"` vs `TCon "Node"` is a mismatch
  (`unify`'s `TCon`/`TCon` arm compares names).
- Program 2: `Main`'s own `Kind` record's self-reference is `TCon "Kind"`, the same
  `TCon` `Geo`'s variant constructors carry (variants get a qualified nominal identity only
  for builtin collisions, `Typecheck_nominal.decl_identity`). `expand_record` refuses a
  name that is a variant, deliberately: dropping that guard for `own_records` would let
  `Geo.Round` pass as the record (the bug `test_foreign_variant_value_not_local_record`
  pins).

What a fix needs: the self-reference must name the record unambiguously in every scope.
The workable design found: give each record a home identity (its declaring module's path
plus its name, e.g. `T.Node`, and a qualified identity for the entry module's own
records), have the guard return `TCon (home, args)`, and have `expand_record` resolve a
home identity through a table filled when the record is first expanded (its fields as
resolved `ty`s with the parameters as placeholders), not through the scope's flat
`env.records`. That needs the home path at each record's declaration and export (a new
env map, or a field in the `env.records` value), and `canon_type_name` must leave home
identities alone. Run `scripts/types-oracle.sh` around it; it touches every recursive
record's inferred type.

## Fixed (2026-12-13)

Done as the investigation above proposed, with the identity computed by the existing
nominal pass rather than a new env map.

- `Typecheck_nominal.compute` also collects user record declarations. A record whose
  short name is declared at two or more places of the program (records, variants or
  aliases) gets a home identity, always entry-qualified so the flat namespace never
  resolves it on its own: `Main.T.Node`, `Main.Kind`. Every written reference that
  lexically means that record is recorded by span (`record_refs`), by the same rule
  `resolve` uses for colliding variants. A program with no such record is unchanged.
- `surface_ty`'s cut-off for a self-reference returns `TCon (identity, args)` instead of
  `TCon (bare, args)`, and the first time it does, files how to expand it
  (`record_home_defs`: the key its fields spell it by, its parameters, its field types
  and the scope they resolve in).
- `expand_record` expands an identity from that table, in that scope, whatever scope it
  is called from. So `T.two().next` in `Main`, built inside `T`, still means `T.Node`.
- `canon_type_name` leaves an identity alone. `display`, `refine_name` and `bare` map it
  back to the short name, so messages print `Node` and TIR, mangling and the CAS see the
  program as before. When two types would print alike (`Kind` the record against `Kind`
  Geo's variant), the message prints the identity (`Test.Kind`); the narrowed "expected
  ... but got ..." headline for a part of a literal now goes through the same
  `qualify_if_alike`.

The table is reset with the nominal tables at the start of each module check.

Tests: `test/test_compiler.ml`, group `tag_and_typestate`: both programs above, a value
built inside `T` read from `Main`, `Main`'s fields not leaking into `T.Node`, the foreign
variant still rejected (and printed apart), and two same-named recursive records in
sibling modules. `test/test_codegen.ml`: the first program interpreted and compiled.
