# `[P3]` An import used only for its constructors is called unused

```march
mod Third do
  import Own                                  -- "Unused import: nothing from `Own` is used."
  fn flip(c : Own.Colour) : Own.Colour do
    match c do
      Red -> Blue
      Blue -> Red
    end
  end
end
```

When the entry has a type `Colour` with a `Red` too, the import is what makes `Red` mean `Own.Red`:
without it the program is refused (`entry_module_reference`). So the advice breaks the program. When no other
type has such a constructor, the program works without the import.

`record_use` marks an import when a function of it is named. Constructors, in expressions and in
patterns, never mark one.

Done when `test/imports/imported_constructor` with the two functions `blue` and `red` taken out of
`lib/third.march` compiles without the warning.
