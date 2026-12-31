# The lexer's interpolation state leaked from one parse into the next

Logged 2026-12-25. Fixed 2026-12-25. Found while holding the March parser's
diagnostics equal to the OCaml parser's (`selfhost/parse.march`).

`lib/lexer/lexer.mll` keeps where it is inside a string interpolation in two
globals, `interp_depth` and `interp_triple`. Nothing reset them. A parse that
stopped inside `${ ... }` (a syntax error there) left `interp_depth` above
zero, and the next parse in the same process started with it.

In that next parse the first `}` outside any interpolation was read as the
END of an interpolation. The lexer then went on reading string text, so the
code after the brace up to the next `"` became one string token.

```march
mod T do
  fn f() do g(}) end
  fn h() do "a" end
end
```

A fresh process reports the stray `}` at line 2, column 14. After a failed
parse of `mod T do fn f() do "a ${ ) " end end` in the same process, the
same text was reported at line 3, column 12.

One compiler run parses one program and exits, so `march FILE` never showed
it. A process that parses many texts did: the language server, the REPL, and
any test that parses more than once.

## Fix

`lib/parser/parse.ml` resets both globals at the start of every parse
(`reset_lexer`, called from `tokens ()` and `run`).

Regression test: `test/test_compiler.ml`, "a failed parse leaves no
interpolation state". It fails without the fix.
