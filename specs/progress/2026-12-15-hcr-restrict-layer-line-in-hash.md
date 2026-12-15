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

## Fixed 2026-12-15

Confirmed first: with a scoped `restrict` added to
`test/test_hcr_hash_stability.ml`'s fixture, adding a function above it
moved the hot-reload hashes of both `scoped` and
`scoped$restrict0$auth_layer`.

Neither option in the todo was needed. By the time hashes are taken,
`Authority.restrict_layer` is inlined into the layer fn, so its
`"<file>:<line>"` is a plain string literal in a `let`. `lib/cas/serialize.ml`
now sets `restrict_site_canon` while `serialize_fn_def ~canon_sites:true`
writes a fn named `<host>$restrict<N>$auth_layer`, and inside it writes a
`"<file>:<digits>"` literal with the line as 0. That literal is the layer
fn's only one of that shape (the scope text is `Cap("…")`-shaped). Only the
hash changes: the layer still carries the real line, so refusals still name
it.

Test: the fixture's `scoped` and its layer fn are now required to keep their
manifest lines when a function is added above them. Fails on the old
serializer, passes now; the other `hcr*` compiler tests pass.
