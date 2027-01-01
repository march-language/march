# A library's call into the entry module typechecked, then failed (fixed)

> **Changed on 2026-12-31:** a library's reference to the entry module is now a type error
> (`2026-12-31-library-refers-to-entry-module.md`). What is below still serves `Entry.f` inside the
> entry file, and test files that call each other. `test/native/library_calls_entry` became
> `test/native/entry_names_itself.march`.

`Entry.f(x)` written in a module from another file passed the typechecker, then
stopped the interpreter with "unbound variable: Entry.f" and did not compile
("`Entry.f` is not a function in scope").

The entry module is unwrapped: its `fn f` is a top-level `f` for the
interpreter, TIR, the capability rows and the contract table.
`Desugar.strip_entry_self_qual` removes the `Entry.` prefix in the entry file
only, so a reference from another file matched nothing.

## Rewriting it to `f` is not the fix

The bare name can mean something else where the reference is written. The entry
file already had that bug:

- `fn p(id : Int) do A.id(id) end` in `mod A` called the parameter (a type error);
- `A.id(n)` in a nested module with its own `fn id` called that `id`, silently,
  interpreted and compiled.

## What it does now

- **Desugar** strips the prefix only where the bare name still means the
  entry's member. Otherwise a public fn's reference stays `Entry.f`, as in a
  library. Only public fns have a dotted name in the typechecker, so a hidden
  `let`, private fn or extern is refused ("another `base` is in scope and hides
  it"); it used to mean the local without a word.
- **Interpreter** (`eval_module_env`): the entry's fns are also bound as
  `Entry.f`, from the start, as forwarders to the entry's scope.
- **Lowering** (`Lower_state._entry_members`): `Entry.f` resolves to the
  definition. A fn referenced that way is defined as `f$u`, through the
  existing `_entry_builtin_shadows`, so no local or module fn can capture the
  reference in TIR. A program with no such reference lowers as before.
- **Checks that follow references** (`March_ast.Entry_module`): the capability
  rows (`Cap_rows.resolve_ref`) and the contract lookup
  (`Refine_resolve.resolve_def_key`) try the entry's bare key last. Without
  this, `main needs IO.Console` could reach a file read through a library, and
  `Entry.pos(-9)` was not checked against `pos`'s precondition. Neither showed
  before, because the call could not run.

When the entry shares a stdlib module's name (`mod List`), `List.length` in a
library is still the stdlib's; in the entry file it is the entry's.
The interpreter's final environment has the stdlib's too: the law prover
(`Lemma_reduce`) evaluates the stdlib's theorems there, and an earlier version
that exposed the entry's lost five proofs in programs with a user `mod List` or
`mod String` (`test_entry_sharing_a_module_name`; the refine oracle found it).

## Found on the way

A local recursive fn named like a fn of its own nested module called the
module's fn: `fn go(k) do .. go(k - 1) .. end` inside a module with `fn go`.
`qualify_module_refs` did not count the local fn as bound in its own body.

## Tests

`test/native/library_calls_entry` (interpreted and compiled against one
expected file), `test/errors/refinement_violated_22`, `test/errors/cap_grant_exceeded_4`,
`test/errors/unknown_qualified_name_10`.

Depends on `2026-12-28-early-use-of-a-generic-function-unchecked.md`: before
it, a library's wrong-typed call into the entry was accepted, and would now run.
