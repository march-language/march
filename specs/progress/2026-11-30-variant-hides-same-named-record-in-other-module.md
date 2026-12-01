`[P2]` A variant type in one module hid a same-named record type in another: fixed 2026-11-30.

Found while fixing #1199 (`2026-11-30-record-field-sibling-type-capture.md`).

```march
mod Geo do
  type Kind = Round | Square
end
-- in Main (another file on MARCH_LIB_PATH, or the enclosing module):
type Kind = { label : String }
let k : Kind = { label: "mine" }     -- was: expected `Kind` but got `{ label : String }`
fn pick(k : Geo.Kind) ...            -- was: `Geo.Kind` meant Main's record
let k : Kind = Geo.Round             -- was accepted by the typechecker's record expansion
```

The last form was the dangerous one: with a field access after it, a native build succeeded and
the program printed a garbage tag, while the interpreter failed at run time.

**Causes and fixes** (all in the typechecker):

1. `surface_ty` (and `lenient_ty` in `typecheck.ml`) skipped record expansion when the bare name
   is also a variant (`name_is_variant`, which sees every module's constructors). Now
   `record_expandable` lets a record in `env.own_records` win. `own_records_in` sets that field
   on entry to the entry module and to every nested `DMod`: the records the module declares, plus
   its enclosing modules' records that it does not redeclare, so a bare name means the innermost
   declaration.
2. `expand_record` expanded a nominal `TCon "Kind"` naming the variant into the record's fields
   from every direct caller (only `expand_record_ref` had the guard), which is what let a variant
   value pass as the record. The guard now lives in `expand_record` itself.
3. A module's record export (`new_records`) re-published records it merely inherited from the
   enclosing scope under its own prefix, so Main's `Kind` answered to `Geo.Kind`. Inherited
   bindings (physically the outer env's) are skipped, as `new_types` already did.

**Still open.** A record that mentions its own type and shares its name with a foreign variant
still cannot be read through the recursive field
(`specs/todos/2026-11-30-recursive-record-field-loses-its-module.md`).

Tests: `test/test_compiler.ml` `test_local_record_not_hidden_by_foreign_variant`,
`test_foreign_variant_value_not_local_record`,
`test_enclosing_record_not_hidden_in_child_module`,
`test_child_variant_still_shadows_enclosing_record`.
