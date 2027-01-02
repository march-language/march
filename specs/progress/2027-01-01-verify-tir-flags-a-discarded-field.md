# `--verify-tir` flags a field that a branch statement throws away

`[P3]` A false alarm, and an old one. In

```march
if c do r.text else r.other end
string_byte_length(r.text ++ r.other)
```

the value of the `if` is thrown away. Perceus takes no reference for it and releases none, which is right: 50,000 rounds
leave nothing alive. The verifier still reports `rc-balance/over-release`: `a field of it is the arm's result, not dup'd
(the case binding would own a borrowed reference)`. There is no binding.

Done when the check in `lib/tir/tir_verify_rc.ml` that says this knows that the case is the first half of an `ESeq`, and still
reports the same field when a `let` binds the case (`specs/progress/2027-01-01-branch-value-field-released-twice.md`).

## Fixed 2027-01-02

`Tir_verify_rc.eval` carries `dropped`: this expression is the first half of an `ESeq`. It reaches the arms of a case and the body
of a `let`, not what the `let` binds, and it turns this one check off.

Test: `test_tir_verify_rc_discarded_field` (`test/test_codegen.ml`): a dropped case, a dropped case in an arm of another, and two
with a `let` that are still reported.
