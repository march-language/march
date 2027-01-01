# `Authority.check`: resolve a path target once per check, not once per layer

**Filed:** 2027-01-01, with `specs/progress/2027-01-01-authority-launch-keeps-request.md`.

A path check resolves its target (`cap_realpath`; `canon` in `runtime/march_authority.c`, several
`lstat` calls) in every layer that has a path scope for it. A function frame over a launch layer
resolves it twice; a launch grant over a scoped request adds a third. Measured natively: 0.95 µs
for one layer, 1.8 µs for two.

The answer cannot differ between layers unless the filesystem changes during the check, and one
resolution for the whole check is the more consistent reading anyway. `march_cap_rt_check_layers`
can resolve lazily at the first layer that needs it and hand the result to the rest (`pin_path`
already walks every layer with one real path, `admits_real`). The March policy can do the same in
`first_refusal`. The differential and conformance suites cover the answers.
