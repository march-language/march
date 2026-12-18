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

## Fixed (2026-12-17)

Confirmed before the change: `--dump-tir` shows `main` building `alloc Option.Some($t1)` with
`$t1 : Option('_)` and binding it as `Option(Option(String))` for the inlined `is_some`; the
`--emit-llvm` output stores `inttoptr i64 0` for `None`, passes it through unchanged as the
`Some`, then loads a tag from `getelementptr i8, ptr %ld7, i64 8`. The encode site asked
`niche_payload_ok(Option('_))` and got true (`repr_of` says Boxed for it), so the outer `Some`
was niche (raw payload); the decode site classified `Option(Option(String))` as Boxed.

`Kind.niche_payload_ok` now answers false for a niche-shaped type applied to a `TVar` argument,
next to the existing arm for a niche-shaped type with no arguments. Its guard is the same
predicate the erased convention uses at every other site (`llvm_case`'s abstract-arg niche path,
`emit_vault_opt_reencode`): such a value IS niche-encoded, so its `None` is raw 0 and it can't be
a niche payload. Every site that decides how an `Option(Option('_))` is laid out asks this
function (EAlloc's Some and None arms, EReuse, `repr_of` and so the decode in `llvm_case`, drop
glue, `ensure_adt_eq_fn`, `alloc_contract`), so they all move to Boxed together, which is what
they already agreed on for `Option(Option(String))`. `Option('_)` itself is unchanged (still
Niche by the erased convention). The fix belongs here rather than in mono: a caller whose inner
type is genuinely never fixed has nothing to default it to, and the two types still have to agree
on a layout.

Verified:
- `test/native/nested_option_unknown_inner.march` (compiled, interpreted, `--target js`, one
  `.expected`): `is_some`, `is_none`, `to_list`, `unwrap_or`, `zip`, `Some(Some(None))` and
  `Array.get(Array.from_list([Some(None)]), 0)` on an unknown inner type, then pinned to
  `Option(Int)` and `Option(Float)`. Before the fix the compiled run died with SIGSEGV at 0x8 on
  the first row, and each of the seven unknown-inner calls, compiled alone, crashed the same way;
  after it, all three backends match.
- `MARCH_SANITIZE=1` build of the fixture runs clean with matching output. `--rc-trace`: no
  Option cell live at exit (the 3 live objects are `println`'s, as in any program).
- `MARCH_REPR_AUDIT=1`: 0 types flagged across the codegen suite (112 reports) and across all
  476 `test/native` fixtures that compile standalone. The audit keys conflicts by payload, so it
  could not see this bug (`Option('_)` vs `Option(String)` payloads) before the fix either.
- `scripts/oracle-base.sh --base d48045935 ir`: only the new fixture plus `native_gpu_cpu`,
  whose IR embeds the compiler's absolute `stdlib/gpu.march` path in an assert message; diffed
  against a base compiler built from `d48045935`, that path is the only difference. TIR snapshots
  unchanged.
