# `[P3]` `--jit`: `==` on a user type sharing a stdlib type's name and constructors fails to compile (2026-12-22)

Found while fixing `specs/progress/2026-12-21-user-csvrow-breaks-csv-layout.md`.

```march
mod J5 do
  needs IO.Console
  type CsvError = CsvParseError(Int) | FileError | Third(String)
  derive Eq for CsvError
  fn main() do println(to_string(CsvParseError(1) == CsvParseError(1))) end
end
```

Interpreted and compiled print `true`. `march --jit` fails:

```
march --jit: LLVMParseIRInContext: repl_0:798:5: error: duplicate case value in switch
    i32 0, label %t0_FileError13
```

A JIT session freezes its collision set to the prelude's (`Collision_set.frozen`), so the user's
type and `Csv.CsvError` are not marked colliding. The generated equality function looks its
constructors up by the short type name and appears to collect both types' constructors, two of
them with tag 0 (not confirmed). `derive Show` and `match` on the same type work.
