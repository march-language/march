# `[P1]` Compiled: `M.compare(a, b)` on strings or ints runs the builtin, not the module's function

A module that defines its own `compare` is ignored by a compiled program when
the function is called from another module with `String` or `Int` arguments:
the builtin `compare` runs. The interpreter calls the module's function. Both
`--compile` and `--compile --opt 2` are wrong.

## Reproduction

`lib/a.march`:

```march
mod CmpLib do
  type CmpRec = { n : Int }

  fn compare(_a : String, _b : String) : Int do 42 end
  fn other(_a : String, _b : String) : Int do 42 end
  fn inside() : Int do compare("a", "b") end
end
```

`lib/b.march`:

```march
mod CmpInts do
  fn compare(_a : Int, _b : Int) : Int do 42 end
end
```

`lib/c.march`:

```march
mod CmpRecs do
  fn compare(_a : CmpLib.CmpRec, _b : CmpLib.CmpRec) : Int do 42 end
  fn inside() : Int do compare({ n: 1 }, { n: 2 }) end
end
```

`main.march`:

```march
mod CmpMain do
  needs IO.Console
  fn main() do
    println("strings, qualified: " ++ int_to_string(CmpLib.compare("a", "b")))
    println("other name: " ++ int_to_string(CmpLib.other("a", "b")))
    println("strings, inside the module: " ++ int_to_string(CmpLib.inside()))
    println("ints, qualified: " ++ int_to_string(CmpInts.compare(1, 2)))
    println("records, qualified: " ++ int_to_string(CmpRecs.compare({ n: 1 }, { n: 2 })))
    println("records, inside the module: " ++ int_to_string(CmpRecs.inside()))
  end
end
```

```
$ MARCH_LIB_PATH=lib march main.march          # interpreted: every line is 42
$ MARCH_LIB_PATH=lib march --compile -o prog main.march && ./prog
strings, qualified: -1          <- wrong
other name: 42
strings, inside the module: 42
ints, qualified: -1             <- wrong
records, qualified: 42
records, inside the module: 42
```

So: only the name `compare`, only a call from outside the module, only when
the arguments are `String` or `Int` (a record goes to the right function).
No diagnostic either way.

## Where to look

`compare` is in the builtin name list of `lib/tir/defun.ml` (with
`compare_int`, `compare_string`), and `lib/tir/mono.ml` and `lib/tir/lower.ml`
give the name special treatment for the `Ord` interface. A qualified call
probably loses its module once it is lowered and is then taken for the builtin
by its bare name and argument type. Other names in that list (`hash`, `show`,
`eq`) deserve the same test.

## How it was found

`forge/march/text.march` had `ForgeText.compare` (the byte order of two
strings, as OCaml's `String.compare`). A deliberate break that swapped its
sign did not fail `forge/test/test_forge_march.ml`: the function was never
called. It is named `ForgeText.order` now, and `ForgeVersion.compare` is
`ForgeVersion.order`, to stay clear of the name.
