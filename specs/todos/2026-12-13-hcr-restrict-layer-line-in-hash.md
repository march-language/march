`[P3]` Hot reload: an `Authority.restrict` layer's hash includes its source line.

Found while fixing `specs/progress/2026-12-07-hcr-impl-hash-churn-on-added-function.md`
(2026-12-13). `lower_restrict` (`lib/tir/lower_expr.ml`) builds the layer function
`<encl>$restrict<N>$auth_layer()` as `Authority.restrict_layer(where, text)`, where
`where` is the string `"file:line"`. The line is in the function's body, so adding a line
above a `restrict` changes the layer function's hot-reload hash, and the hash of the slot
that folds it in. `forge deploy hot` then redeploys a function that did not change.

The panic-site fix does not cover it: that one recognises the `__panic_site` call, and
here the position is inside a string literal.

Options: pass the line as a separate Int argument so the serializer's `site_canon` can
zero it, or name the site by its ordinal in the enclosing function (already in the layer
name) instead of by line.

Not verified with a repro; reasoned from the lowering code.
