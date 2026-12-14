# A call with too few arguments inside a nested module typechecked

**Date:** 2026-12-14
**Filed:** 2026-12-14, after the `stdlib/json.march` merge break between
march-language/march#1503 and march-language/march#1518.

## What happened in the stdlib

#1518 gave the private `Json.parse_value` two more parameters
(`parse_value(s, i0, d, max)`). #1503, written before that, called it from
`parse_member_pairs` as `parse_value(s, v0)`. After main was merged into
#1503 (commit `ee34216`), the program built; compiled `Json.parse_members`
answered `Err("nesting deeper than 17 levels")` (garbage in the two missing
arguments) and the interpreter stopped with `arity mismatch: expected 4 args,
got 2`. 228dd22 fixed the call.

That case was **not** a typechecker gap. The `EApp` arity rule rejected it:

```
stdlib/json.march:535: Function `parse_value` expects 4 arguments, but got 2.
```

It was hidden because `bin/main.ml` (`user_diag_file`) drops every diagnostic
spanned in a stdlib file, errors included. The guard for exactly that is
`test_stdlib_internal_errors_ratchet` (compiler suite), which fails on any
error-level stdlib diagnostic. On `ee34216` the `test (ubuntu-24.04,
compiler)` CI job was cancelled by the next push, so the ratchet never ran on
the broken tree. Nothing in the typechecker needed changing for it.

## The gap that did exist

Trying the shapes from the report (`pfn`/`fn`, annotated or not, match
scrutinee, callee before or after, recursive group) found every one already
rejected at a file's top level, and every one **accepted inside a nested
module**:

```march
mod Main do
  mod Reader do
    pfn parse_value(s, i, d, max) do ... end
    fn go(s) do
      let _ = parse_value(s, 1)   -- accepted; arity panic at run time
      0
    end
  end
end
```

Desugar's `qualify_level` rewrites a bare intra-module call inside a nested
module to its qualified spelling, here `Reader.parse_value`. The arity rule
looked that up in `fn_arities` (keyed bare) and `qual_fn_arities` (a nested
module's functions arrive there only at its export step, after its body is
checked; a `pfn` never does), found neither, and skipped the check. The
curried `infer_app` then typed the call as a partial application,
`c -> c -> Result(...)`. With the result discarded it typechecked outright;
as a `match` on `Ok`/`Err` it failed later with three arrow-type
`type_mismatch` errors and a `non_exhaustive_match`, none naming the cause.

Stdlib files are wrapped in their own `DMod` but their top-level functions
are not qualified (desugar runs with the file's own module unwrapped), which
is why `json.march` was checked and a user's nested module was not.

## The fix

`typecheck.ml`: `own_module_fn env name` recognises
`"<cap_qual_prefix>.<f>"` for a function `f` declared in the module being
checked (in `local_fns`); desugar's prefix for a nested module is the same
path as the typechecker's `cap_qual_prefix`. The `EApp` arity rule, for a
dotted name in neither table, uses `f`'s `fn_arities` entry with the usual
conditions, and reports it under the name the user wrote:

```
Function `parse_value` expects 4 arguments, but got 2. [arity_mismatch]
```

Over-application in a nested module is caught the same way. Parameters and
`let`s that shadow the function's name are not qualified by desugar, so they
are not affected.

## Tests

- `test/errors/arity_mismatch_3`: the json shape in a nested module (golden,
  red without the fix).
- Compiler suite, `typecheck`: "arity: nested-module under-application"
  (callee before and after the caller, result discarded; red without the
  fix) and "arity: nested-module calls ok" (correct calls, shadowing by a
  parameter and a local, two modules deep).

## Not fixed here

A nested user module named like a stdlib module (`mod Parser` inside
`mod Main`) cannot call its own `pfn`s at all: a bare `a(x)` reports
`Module Parser does not export a` (`[unknown_qualified_name]`, with
suggestions from the stdlib's `Parser`). Its `fn`s, and the same module named
`P`, check. The golden case uses `mod Reader` for that reason.
