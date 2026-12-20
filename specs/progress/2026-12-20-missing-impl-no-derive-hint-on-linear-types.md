# `missing_impl` no longer suggests `derive` for an always_linear / always_affine type

The `[missing_impl]` diagnostic (`report_missing_impl`, `lib/typecheck/typecheck.ml`) offered
"Add `derive Hash for S1` after the type ..." and a machine fix inserting that line whenever the
type was declared in the file and the interface derivable (Eq, Ord, Show, Hash). For an
`always_linear` or `always_affine` type `derive` is refused (`unknown_derive`), so the fix led
straight into a second error. The golden `test/errors/linear_never_used_16.expected` showed it.

## Fixed

`report_missing_impl` treats the interface as derivable only when the type is not
`always_linear` / `always_affine` (`env.always_linear_types`, `resolves_always_linear`,
`resolves_always_affine`). For those types the note is the plain "Add `impl Hash(S1) do ... end`
to provide an implementation." with no machine fix; an `impl` on such a type is accepted. The one
check covers all four derivable interfaces.

Tests: `test/errors/linear_never_used_16` regenerated (Hash on an always_linear type) and new
`test/errors/missing_impl_11` (Show on an always_affine type), both text and JSON.

Whether `derive` itself should be allowed on these types is open:
`specs/todos/2026-12-20-derive-on-always-linear-types.md`.
