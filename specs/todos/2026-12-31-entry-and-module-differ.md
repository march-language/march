# Code that works at the top level of a program and not in a module

**Logged:** 2026-12-31. All of it is on main. The entry file is unwrapped, so its code is the program's top
level; the same code in a library, or in a second test file, is in a module. Found by building each test file of
the repo both ways (`Test_program.needed` made to answer true, then `march --compile --test FILE`).

- **`derive Json` for two types in one module.** `from_json` fails with "ambiguous interface-method call":
  `test/stdlib/test_derive_json_multi.march`.
- **A module's `let` used in a test, initialised by `from_json`.** Undefined `@TestDeriveJson.shape_missing_args`
  in the LLVM IR: `test/stdlib/test_derive_json.march`.
- **Types with one short name.** `missing_impl` in `test/stdlib/test_same_short_name_types.march`. In the
  interpreter, `==` on such a type can be false for equal values.
- **A handler table and `main needs`.** `cap_bound` cannot trace a function value: `examples/http_test.march`.
- **No `non_tail_recursion` warning** for a function in a module; a hint about an `ambiguous_constructor`
  only there.

When these are fixed, a test run can always use the empty main module (`lib/driver/test_program.ml`).
