# Updating, destructuring and extending a record whose fields are not known

**Landed:** 2026-12-28.

`record_from_list` returns `'a`: nothing says which fields the record has.

```march
let r = record_from_list([("a", 1), ("b", 7), ("c", 9)])
let s = { r with b: 5 }
s.b        -- 5 interpreted, 1 compiled
```

## Cause

The compiler had two ideas of the record's layout. The typechecker's
`ERecordUpdate` arm unified a base of unknown type with a record of the updated
fields alone, so `s : { b : Int }`. Compiled code then trusted that type and
read `b` from slot 0. The cell has `a` there. Nothing ever contradicts the
closed type, since `'a` unifies with it.

`2026-12-27-record-update-unknown-shape.md` kept the base's type open when no
later use could settle it, which fixed the `let` above. The base's type is
settled later in a function parameter, a lambda, a `match` arm or a tuple, so
those stayed wrong, all compiled only:

| Program | Before |
|---|---|
| `fn set(r) do { r with b: 5 } end` on such a record | the result has only `b` |
| `r.b` after `{ r with b: 5 }`, in a function | reads slot 0 |
| `let { b: x } = r`, `match r do { b: x } -> ..` | `x` is slot 0 |
| `x` of `record_put({ x: 1 }, "a", 5)` | `5`: the result kept the old type |

## Fix

**Types.** An update or a record pattern asks an unknown record for a field and
leaves its type a variable, whichever scope it comes from (this replaces the
level test of 2026-12-27). The new constraint `CField (record, field, type)`
waits in `env.pending_fields`. `settle_fields` (`lib/typecheck/typecheck_unify.ml`)
checks it when the record becomes known, `lift_pending_constraints` puts it in
the scheme of a function that generalizes over the record, and `instantiate`
raises it on the caller's record. A read of a constrained field has the
constraint's type. Codegen already had by-name paths for a record whose type is
a variable (`march_record_field_dyn`, `march_record_update_dyn`); it now gets to
use them.

A function that updates a parameter therefore takes any record with the field,
where it used to take only a record with that field and no other. That holds for
a type variable written in the signature too (`fn f(r : a) : a`), which used to
be refused.

`record_put` with a literal key is typed as the record it makes.

**What stops typechecking.** A program that gives the result of
`record_put(r, "z", v)` a type without the field `z`: returns it as `P`, passes it
to a `P` parameter, or has it in one `if` with `r`. Such a program ran correctly
only if `z` sorts after every other field; with `a`, compiled code read the
wrong fields. The type does not say which of the two it is.

**Reference counts.** More programs now go through the by-name paths, and those
leaked:

- Perceus dup'd the source of every field read whose type was not an aggregate
  or a closure, with nothing to undo it. A read borrows, whatever the type.
- `Mono` replaced an unresolved type variable by `String`, so such a record was
  released as a String. A variable that stands for a record stays erased
  (`record_tvars`).
- An erased value passed to a function that only reads it lost its scope-end drop.
- `march_record_update_dyn` took a reference to each new value on top of the one
  the caller hands over.
- Releasing a record built at run time freed the cell and not its fields. Its
  shape now carries a mark (a trailing `#`), and the release goes by field kind.
  This also stops `record_put` from giving a record whose `List` field became a
  `String` the shape, and so the drop, of the original.

**REPL.** An erased result was printed as its raw word (`r.b` gave `15`), and a
top-level `let` lost its pending fields before it was generalized.

## Uses checked before the definition

An actor's handler can call a helper written below the actor, and one member of
a module cycle is checked before the other. Such a use unifies with the pass-1
placeholder, which `check_fn` compared with the definition only when the
definition was not generic. `fn h(s) do { s with n: "x" } end` is generic now, so
a handler returning `h(state)` was no longer checked. `check_fn` therefore also
unifies the placeholder with an instance of a scheme that carries a `CField`, and
`close_dep_group` settles the fields its own instances ask for. The same hole for
other generic functions was closed the same day, and the comparison moved out of
`check_fn` and `close_dep_group`:
`specs/progress/2026-12-28-early-use-of-a-generic-function-unchecked.md`.

## Not covered

- What a list or a variant in a field of a record built at run time holds is not
  released with the record: its type is not known. The same goes for any erased value.
- A Float read whose type stays unknown leaves its 24-byte box.
- `specs/progress/2026-12-28-erased-record-equality-and-printing.md`
- `specs/todos/2026-12-28-record-put-computed-key-keeps-type.md`
- `specs/todos/2026-12-28-repl-let-pattern-loses-session-names.md`

## Tests

- `test/native/record_update_unknown.march`, compiled and interpreted, one golden.
- `test/native/record_unknown_release_probe.march`: no object left per iteration.
- `unknown_record_fields` in `test/test_compiler.ml`: what is accepted and refused.
- `repl_session` in `test/test_jit.ml`: both JIT backends.
- `test_fields` in `forge/test/test_impact.ml`: `forge impact` shows the fields a
  function needs (`(a) -> a when a.b : Int`) and says who breaks when a version needs
  one more (`constraint_text` in `lib/driver/api_facts.ml`).
