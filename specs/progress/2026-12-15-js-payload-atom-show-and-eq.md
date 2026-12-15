`[P3]` - [ ] **JS target: `show`/`to_string` of an atom, and `==` on payload atoms.**

Filed 2026-11-17, found while fixing the native payload-atom match
(`specs/progress/2026-11-17-compiled-payload-atom-match.md`; matching now
agrees with the interpreter on `--target js`).

- `to_string(:ok)` (any atom) fails to compile for `--target js`: "builtin
  `atom_to_string` has no JavaScript-target implementation". A nullary atom is
  the JS string `":name"`. A payload atom is `{ $: "name", _0: … }` and should
  print `name(p, …)`, with payloads in repr form, as the interpreter does.
- `:a(1) == :a(1)` is `false` on JS (object identity) and `true` interpreted.
  The native fix is `march_atom_eq` (structural); JS needs the same comparison
  in `runtime/march_runtime.mjs`.

Repro: `if :a(1) == :a(1) do 1 else 0 end` prints 1 interpreted, 0 with
`--target js` under node.

## Fixed 2026-12-15

- `to_string` of an Atom on `--target js`: `js_emit.ml` maps the
  `atom_to_string` builtin to a new runtime function,
  `march_atom_to_string` (`runtime/march_runtime.mjs`). A nullary atom (the
  string `":name"`) prints as itself; a payload atom prints `name(p, ...)`
  with its payloads in repr form, as the interpreter does.
- `==` on atoms: `js_emit.ml` no longer treats `Atom` as a primitive type for
  `==`/`!=`, so atoms go through `march_deep_eq`, which is `===` on a
  nullary atom and structural on a payload atom.

Known limit: a nullary atom nested inside a payload (`:w(:x)`) prints quoted
on JS (`w(":x")`). At run time it is a JS string and cannot be told from a
String.

Test: `test/test_codegen.ml` `payload_atom_codegen` now runs the whole
program under `--target js`, including its `to_string` and `==` lines, and
requires the interpreter's output. Before, those lines were left out.
