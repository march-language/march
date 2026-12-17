`to_string` quotes a String inside a List, Option, Result or tuple (2026-12-16).

Closes `specs/todos/2026-11-05-to-string-container-strings-and-atoms.md` (owner decision of
2026-11-23: quote them) and the "Strings inside a property's input print unquoted" item of
`specs/todos/2026-11-05-test-report-followups.md`.

## What changed

| | before | now |
|---|---|---|
| `to_string("a")`, `println("a")`, `"${s}"` | `a` | `a` (unchanged) |
| `to_string(["a", "b"])` | `[a, b]` | `["a", "b"]` |
| `to_string(Some("a"))`, `Ok("a")`, `Err("a")` | `Some(a)` … | `Some("a")` … |
| `to_string(("a", 1))` | `(a, 1)` | `("a", 1)` |
| `to_string(W("a"))`, `{ s: "a" }` | quoted | quoted (unchanged) |

The same text on the interpreter, compiled native and `--target js`. The escapes are the
ones a String inside a record or a constructor already had (`\"`, `\\`, `\n`, `\t`, `\r`;
UTF-8 text is left readable).

## How

There is no way to ask "is this type variable a String" in March source, so the rule is a
stdlib-only builtin: `__show_elem(x, shown) : String`, where `shown` is `show(x)`. It returns
`shown` quoted and escaped when `x` is a String and `shown` itself otherwise. The prelude's
`impl Show` for `List`, `Option`, `Result` and the tuple arities 2..5 (`stdlib/prelude.march`)
call `__show_elem(x, show(x))` where they called `show(x)`. A user `impl Show` on an element
is still what prints it.

- Typechecker: `lib/typecheck/typecheck_builtins.ml` (the scheme), `typecheck_env.ml`
  (stdlib-only: a user call is a `stdlib_internal` error).
- Interpreter: the builtin in `lib/eval/eval_builtins.ml`; `show_dispatch`'s tuple arm in
  `lib/eval/eval_runtime.ml` uses the same rule (`show_elem`).
- Native: `lib/tir/llvm_emit.ml` has a dedicated arm. Only an element whose static type is
  String calls `march_show_elem` (`runtime/march_extras.c`); every other type returns `shown`
  with one `march_incrc`. `march_show_elem` still classifies `x` at run time, because Mono
  gives a dangling type variable the type String (`println(record_get(r, "y"))` on an Int
  field prints `Some(5)`, not `Some("5")`). Rows in `llvm_builtins.ml`, `defun.ml`,
  `borrow.ml` (both arguments borrowed).
- Native, erased values: `ctor_render` (`runtime/march_extras.c`) no longer keeps the bare
  form beneath List / Option / Result; everything beneath a container is in repr form.
  `ctor_type_shows_elements` is gone.
- JS: an arm in `lib/tir/js_emit.ml` calling the existing `march_show_str`
  (`runtime/march_runtime.mjs`). `march_show_dyn` already quoted.
- WASM: the separate wasm runtime has no `march_show_elem` (it has no
  `march_value_to_string` either, so a list of Strings did not print there before).

## Test-failure reports

A failed `Check.all` printed a String input bare (`s = hello`, `xs = [a]`). `property_report`
(`stdlib/check.march`, the one writer of that report on all three backends) now prints the
input with `__show_elem(x, to_string(x))`, so a top-level String input is quoted too
(`s = "aaa"`), and Strings inside a list or tuple input are quoted by `to_string` itself.
`tuple_parts` already skipped quoted text when it split a tuple into its named parts, so a
comma inside a String input no longer splits a binding. The three assert-report writers
(`lib/errors/test_report.ml`, `march_assert_fail`, `march_runtime.mjs`) did not need a
change: they print what `to_string` gives them.

## Tests

- `test/native/show_container_strings.march`: one program, one `.expected`, run interpreted,
  compiled and under `--target js` (three diff rules in `test/dune`).
- `test/test_reports/properties.march`: two new failing properties (a String input; Strings
  inside a list and a tuple), pinned on all three backends.

## Not changed, on purpose

- `derive Show` prints a String field bare (`derive Show for D` with `D(String)` prints
  `D(a)`, while the same type without the derive prints `D("a")`). The decision covers
  List / Option / Result / tuple only. Filed as
  `specs/todos/2026-12-16-derive-show-string-fields-unquoted.md`.
- Control bytes other than `\n \t \r` are spelled differently by the interpreter (`\x01`)
  and by native / JS (`\001`). This was already so for a String inside a record; it now
  shows inside a list too. Filed as
  `specs/todos/2026-12-16-nested-string-control-byte-escape-differs.md`.
