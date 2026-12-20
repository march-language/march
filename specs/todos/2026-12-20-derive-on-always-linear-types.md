`[P3]` `derive` on an `always_linear` / `always_affine` type is rejected (2026-12-20)

`derive Hash for S`, and every other derivable interface (Eq, Ord, Show, Json), is refused
when `S` is declared `always_linear type` or `always_affine type`. The type never reaches
`Desugar_derive`'s type table (`lib/desugar/desugar_derive.ml`, `expand_derive`), so the error
is the misleading `Unknown type `S` in `derive` — is it declared in this module?
[unknown_derive]`. A hand-written `impl Hash(S) do ... end` is accepted.

Deciding whether to allow `derive` here needs thought, not just plumbing: a derived `hash`,
`eq`, `compare` or `show` READS its argument without consuming it, which is exactly what a
linear value forbids (an affine one may be dropped, but not used twice: `eq(a, b)` followed by
any later use of `a` is a second use). Options: a derived impl that consumes its argument and
hands it back (a different interface shape), allowing `derive` only for affine types whose
fields are all unrestricted, or keeping the refusal and saying so.

Whatever is decided, the `unknown_derive` message should name the real reason ("`S` is
always_linear: derive cannot write an impl that reads it without consuming it") rather than
claim the type is undeclared.

Until then the `missing_impl` diagnostic no longer suggests `derive` for these types (only
`impl`); see `specs/progress/2026-12-20-missing-impl-no-derive-hint-on-linear-types.md`. The
LLVM back end's ambiguous-call message (`lib/tir/llvm_calls.ml`, `Ambiguous_iface_call`) still
suggests `derive` without looking at linearity; the typechecker reports the missing impl first
in every case seen so far, so it is not known to be reachable for these types.
