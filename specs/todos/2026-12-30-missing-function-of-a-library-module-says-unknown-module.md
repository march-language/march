# A function that a library module does not have is reported as an unknown module

`[P3]` Found 2026-12-30 while porting forge.

    # lib/lib.march
    mod Lib do
      fn a() : Int do 1 end
    end

    # m.march
    mod M do
      needs IO.Console
      fn main() do println(int_to_string(Lib.b())) end
    end

    MARCH_LIB_PATH=lib march --check m.march

Actual: ``Unknown module `Lib`. Did you mean `Cli`? [unknown_qualified_name]``.
`Lib` is there; `Lib.b` is not.

Expected: what a stdlib module gets, ``Module `Lib` does not export `b`.``, with
the closest name the module has.
