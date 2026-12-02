# Remove the deprecated `fn main(c : Cap(K))` form

**Landed:** 2026-12-02 (logged as a todo 2026-11-26)

Ocap phase 7b (`2026-11-26-ocap-p7b-retire-cap-values.md`) kept
`fn main(c : Cap(IO.X))` for one release behind the warning `deprecated_main_cap`.
That release shipped (v0.8.0 on 2026-11-29, then v0.8.1), so the form is gone.

## What changed

- `fn main(c : Cap(K))`, every parameter a `Cap` of an authority kind, is the error
  `main_signature`, reported by `Typecheck_retire` with the deprecation's fix (the
  parameters become a `needs` clause, merged into an existing one). Any other parameter
  list is still `main_signature` from `Desugar.check_main_signature`, whose message no
  longer mentions the deprecated form.
- Removed what only the retired form reached:
  - the `cap_narrow` typing: the `EApp` case, `check_cap_narrow_sites`, the
    `cap_producer_ivars` unify hook, `tag_cap_producer_result`,
    `ty_has_tagged_cap_producer`, `cap_narrow_factory_fns`, `cap_narrow_sites`;
  - the `Cap(IO)` capability-for-capability report: `Typecheck_unify.report_cap_mismatch`,
    `cap_pair_of`, `cap_mismatch_sites`, `refine_cap_mismatches` and the `cap_mismatch`
    fold in `check_main_grant`;
  - the `cap_root_broad` suppression rule in `Errors` (its collector went in 7b);
  - the D34 `declared_io_caps` comparison and `rs_type_mismatch` in `solve_role_roots_full`;
  - `main_request_caps`' parameter half, the `` `Params `` grant form, and
    `main_request_fix`'s `~form`;
  - the `cap_narrow` and `root_cap` builtins in the typechecker (and
    `noncallable_builtin_values`, whose only member was `root_cap`), the interpreter, the
    LLVM backend (`march_cap_narrow` in the runtime, the `root_cap` atom) and the JS
    backend; `defun`, `borrow`, `witness` and `tir_verify` name lists;
  - `add_param_fix`, `cap_param_name`, `all_calls_in_decls`, `main_clause_of`;
  - the compiled entry's N-argument `march_main_entry_thunk` and the interpreter's
    per-parameter `main` arguments (a `main` never has parameters now);
  - the orphan `lib/tir/cap_passing.mli` (its `.ml` went in phase 7);
  - the codes `deprecated_main_cap`, `cap_mismatch`, `cap_narrow_invalid`, `cap_widen` and
    `cap_root_broad`, which nothing emits any more, with the `deprecated_main_cap` and
    `cap_widen` explain pages.
- `root_cap` and `cap_narrow` are no longer bound. The checker still answers a reference
  with `root_cap_reference` / `cap_narrow_retired` (never "I cannot find"); a bare
  `cap_narrow` passed as a value is now reported too.
- Kept: `Cap(X)` for proof capabilities, `mint_cap()`, `cap_impl`, `cap_dict`.

## Tests

- `test/errors/main_signature_2` (was `deprecated_main_cap_1`) and `main_signature_3` (was
  `test/native/main_cap_io`, whose dune rule and refine-audit baseline lines are gone) pin
  the error and its fix. On the pre-change compiler both programs check with exit 0 (a
  warning); now exit 1 with `[main_signature]`, and the fix leaves a program that checks.
- `test_eval`'s `main(cap : Cap(IO))` case asserts the rejection instead of the run.
- Witnesses of removed checks (`cap_widen_*`, `cap_root_broad_3`, `cap_mismatch_*`,
  `reject/t55`, `t153`–`t155`) now pin that their programs are still rejected, as
  `cap_narrow_retired`; the proof-cap forge unit tests likewise. `cap_grant_12` and
  `reject/t143` (the deferred `from_json` zonk) pinned `x` through `cap_narrow(x)`; they
  pin it through a proof capability's consumer now.
- Test sources that still wrote the old `main` were moved to `needs`.
