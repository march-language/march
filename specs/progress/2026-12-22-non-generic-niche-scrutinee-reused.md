# `[P1]` FBIP reused the payload of a non-generic Option-shaped scrutinee (compiled) (2026-12-22)

Found by running the programs that
`specs/progress/2026-12-22-discarded-closure-call-result-leaks.md` changed under glibc's malloc
checks: `test/native/csv_niche_row.march` aborted in `malloc_consolidate`. The bug is older;
that change only made it reachable from `Csv.each_row_with_header`.

```march
type Read = Eof | Line(List(String))
match next(k) do
  Eof -> Err("eof")
  Line(xs) -> do
    let _ = eat(xs)
    Ok("done")            -- built in the list cell `eat` freed
  end
end
```

`Read` is a niche: `Line(xs)` IS the list pointer, with no cell of its own.
`Perceus_core.scrutinee_shares_payload_storage` says so for `Option(String)`, whose payload is in
its type argument, but `Kind.repr_of` answers Boxed for a non-generic type, which has none.
Codegen asks `Kind.niche_repr_of_concrete` for that case (`Llvm_case`'s `effective_repr`); this
predicate did not. So the arm got a release of the scrutinee. At the arm's head codegen drops it,
which is why this went unseen; when FBIP could move it down to an allocation of the same arity,
it became `reuse scrutinee as Ok(..)`, after the payload's last use.

Fix: the same `niche_repr_of_concrete` case in `scrutinee_shares_payload_storage`. The RC
verifier uses the same predicate, so it now judges these matches as codegen emits them.

Test: `test/native/niche_scrutinee_reuse.march` (consumed, statement, ignored, returned, String
and Int payloads, and a scrutinee read again after the match; each also checks that nothing
leaks). It aborted with `RC underflow` before, at `--opt 0` and `--opt 2`. Clean under valgrind
with `MARCH_MALLOC=libc`; the CSV fixtures pass under `glibc.malloc.check=3`.
