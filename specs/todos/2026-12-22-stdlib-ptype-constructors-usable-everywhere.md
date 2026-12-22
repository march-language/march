# `[P3]` A stdlib `ptype`'s constructors can be used from any module (2026-12-22)

Left over from PR #1609: `stdlib/file.march` built `Seq.Seq(...)`, a constructor of the
private `ptype Seq` in another module, and the native checker accepted it (only the browser
build refused). User code can do the same:

```march
mod Main do
  needs IO.Console
  fn main() do
    println(to_string(List.length(Seq.to_list(Seq.Seq(fn (acc, f) -> f(acc, 1))))))
  end
end
```

`march` runs this and prints `1`. The language reference says so
(`specs/lang/modules.md`, "What `ptype` hides depends on where the type is declared").

## Two user modules: already refused

Tried `ptype` and `opaque type`, each with a bare constructor, `H2.Wkey`, `H2.Secret.Wkey`, and
both forms in a pattern; from the enclosing module, a sibling module before and after the
declaring one, and an entry file with the module on `MARCH_LIB_PATH`, with and without
`import`. All 50 programs are refused ("I don't know a constructor called ..."); the same 25
with a plain `type` run. So the gap is the stdlib alone.

## Cause

The parser makes a `ptype` a private type with PUBLIC constructors (`lib/parser/parser.mly`,
the `PTYPE` rule; the `OPAQUE TYPE` rule marks its constructors private). In user modules the
export step hides them because the type is private. A stdlib module reaches a program through
paths that look only at the constructor's own visibility.

## What refusing it would break

Measured with a parser that marks a `ptype`'s constructors private: `march --check` over the 146
tracked `.march` files that mention any of the 95 stdlib `ptype` constructors, against the
unpatched compiler.

| where | files that stop compiling |
|---|---|
| stdlib | 1: `http_static.march` (`File.FileStat`, `File.RegularFile`, `File.Directory`) |
| test | 12: `cap_conformance/file_allowed`, `captures/escape/{closure,record,returned,returned_write,table}`, `native/{file_close_flush_error,file_error_ctor_match}`, `stdlib/{test_file,test_file_dir,test_file_handle,test_seq}` |
| examples, forge, bench, specs/lang | 0 |

Every one uses a constructor of `File.FileError`, `File.FileKind`, `File.FileStat` or `Seq.Step`:
types a caller has to match on or build (`Seq.fold_while` takes a callback returning
`Continue` or `Halt`). Doctests are not typechecked, so they were not measured. User projects
were not measured either; they match on `File.NotFound` for the same reason.

## Recommendation

Two steps, both the owner's call since the second rejects programs that compile today:

1. Declare those four types `type` instead of `ptype`. They are public API already, and nothing
   breaks.
2. Then mark a `ptype`'s constructors private in the parser, as `opaque type` does. With step 1
   no tracked file breaks. A user program that builds `Decimal.Decimal(3, 2)`,
   `BigInt.BigInt(true, [1])` or `Seq.Seq(...)` stops compiling, which is the point: those
   skip the invariants the module's own functions keep. Say in the message that the
   constructor is private to its module, not that it is unknown.

Naming a stdlib `ptype` in an annotation (`ConsistentHash.HashRing(String)`) should stay
allowed; the stdlib, `test/` and `specs/lang/types/accept/t31`, `t34` rely on it.
