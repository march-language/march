`[P3]` Laws for `Enum` and `Sort` functions that loop in a nested `go` (2026-11-15)

`List.zip`, `unzip`, `enumerate`, `concat` and `split_at` are done (`len_zip`, `unzip_zip`,
`split_at_parts`, `split_at_rejoin`, `concat_append` and others in `stdlib/list.march`): their
loops were lifted to top-level `pfn`s and proved through accumulator lemmas.

The same is still wanted for `Enum.count`, `Enum.sum`, `Enum.product`, `Enum.with_index`,
`Sort.reverse_list` and `Sort.append_list` (found by the 2026-11-16 coverage sweep): each loops
in a nested `go`.

Lifting changes the compiled code's shape, so run `bench/list_ops.march` before and after.
Follow-up to `progress/2026-11-15-stdlib-laws-pass.md`.
