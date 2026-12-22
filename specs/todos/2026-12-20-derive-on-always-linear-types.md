`[P3]` `derive` on an `always_linear` / `always_affine` type is rejected (2026-12-20)

`derive Hash for S`, and every other derivable interface (Eq, Ord, Show, Json), is refused
when `S` is declared `always_linear type` or `always_affine type`. A hand-written
`impl Hash(S) do ... end` is accepted. Open: whether some of these derives should be allowed.

Deciding whether to allow `derive` here needs thought, not just plumbing: a derived `hash`,
`eq`, `compare` or `show` READS its argument without consuming it, which is exactly what a
linear value forbids (an affine one may be dropped, but not used twice: `eq(a, b)` followed by
any later use of `a` is a second use). Options: a derived impl that consumes its argument and
hands it back (a different interface shape), allowing `derive` only for affine types whose
fields are all unrestricted, or keeping the refusal and saying so.

**The message is fixed (2026-12-22).** It used to say the type was unknown ("Unknown type `S`
in `derive` — is it declared in this module?"), because `Desugar_derive.collect_type_defs`
skipped these declarations. It now says `S` is declared `always_linear` (or
`always_affine`), so each value can be used only once, and a derived impl would spend that
use on reading it. The code is still `unknown_derive`. Test: `test/errors/unknown_derive_2.march`.
Allowing a derive means replacing the `Used_once` arm of `Desugar_derive.expand_derive`.

Until then the `missing_impl` diagnostic no longer suggests `derive` for these types (only
`impl`); see `specs/progress/2026-12-20-missing-impl-no-derive-hint-on-linear-types.md`. The
LLVM back end's ambiguous-call message (`lib/tir/llvm_calls.ml`, `Ambiguous_iface_call`) still
suggests `derive` without looking at linearity; the typechecker reports the missing impl first
in every case seen so far, so it is not known to be reachable for these types.
