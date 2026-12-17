# `[P1]` `Option.is_some(Some(None))` segfaults when compiled (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Compiled only: the interpreter and JS print `true`.

```march
println(to_string(Option.is_some(Some(None))))   -- compiled: SIGSEGV at 0x8
```

It needs the inner type to be left unknown; `let n : Option(Int) = None` first avoids it. The
fuzzing run also reported it for `Option.is_none`, `unwrap_or`, `to_list`, `zip`,
`Some(Some(None))`, and `Array.get(Array.from_list([Some(None)]), 0)` (not re-run one by one).

Cause, read from the TIR and source: the caller builds `Option(Option('_))` while the inlined callee
matches on `Option(Option(String))`. `Kind.niche_payload_ok` (`lib/tir/kind.ml`) says an
`Option('_)` payload is safe, because `repr_of` answers `Boxed` for it, yet its values use the
null-pointer encoding everywhere else. So `Some(None)` is built as a raw null, and the callee,
which expects a boxed cell, reads its tag at address 8.
