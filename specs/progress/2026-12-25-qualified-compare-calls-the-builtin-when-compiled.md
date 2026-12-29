# Compiled: a library function named like an interface method is the one called

Fixed 2026-12-29. The report is below; what it turned out to be comes first.

## Cause

Not the builtin, and not only `compare`. A module in another file
(`MARCH_LIB_PATH`) could define `compare`, `eq`, `show`, `hash`, or a function
named like a method of a user's interface, and a compiled call to it ran the
interface's impl for the first argument's type. Two passes find an interface
method by stripping the module prefix, so `Util.eq` could become `Eq$Int.eq`:
`Lower_state.resolve_iface_method` and mono's `find_iface_impls`.

Modules in the entry file were already protected
(`2026-11-10-user-stdlib-name-collisions.md`): lowering gives such a function
its own name, `Util.eq$u`. Library modules had no row in that table.

A second gap hit entry-file modules too. The check for "this is a user's
function" compared the name as written, so `Sub.eq` inside `Util`, `show`
inside `Util.Sub`, `eq` after `import Util`, and `U.eq` after `alias Util as U`
were not recognised.

## Fix

- `Lower_state._library_shadows`: the rows for library modules, qualified names
  only. It is in effect in library files, and the entry's table includes it.
  The stdlib never sees it. A module counts as a library by the file of the
  declarations inside it (`Lower_state.decl_is_library`): the loaders wrap each
  file in a module with no span, and going by that span renamed stdlib fns too.
- `Lower_state.names_user_fn` replaces the exact-name check. It also tries the
  name below the current module and each enclosing one, and through this
  module's own imports and aliases. The program-global alias tables are left
  out: an import in one module must not take a method call away from its
  interface in another.
- `resolve_use_alias` maps an alias's expanded name through the table.

If the entry file and a library both define `Util.eq`, each file calls its
own: the entry's is `Util.eq$u` and the library's `Util.eq$u$u`.

## Test

`test/test_codegen.ml`, group `library_fn_named_like_method`: interpreted,
compiled dev and `--opt 2`. With the old compiler every line but the last is
wrong. A second case checks that a stdlib fn keeps its symbol.

# The original report


A module that defines its own `compare` is ignored by a compiled program when
the function is called from another module with `String` or `Int` arguments:
the builtin `compare` runs. The interpreter calls the module's function. Both
`--compile` and `--compile --opt 2` are wrong.

### Reproduction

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

### Where to look

`compare` is in the builtin name list of `lib/tir/defun.ml` (with
`compare_int`, `compare_string`), and `lib/tir/mono.ml` and `lib/tir/lower.ml`
give the name special treatment for the `Ord` interface. A qualified call
probably loses its module once it is lowered and is then taken for the builtin
by its bare name and argument type. Other names in that list (`hash`, `show`,
`eq`) deserve the same test.

### How it was found

`forge/march/text.march` had `ForgeText.compare` (the byte order of two
strings, as OCaml's `String.compare`). A deliberate break that swapped its
sign did not fail `forge/test/test_forge_march.ml`: the function was never
called. It is named `ForgeText.order` now, and `ForgeVersion.compare` is
`ForgeVersion.order`, to stay clear of the name.
