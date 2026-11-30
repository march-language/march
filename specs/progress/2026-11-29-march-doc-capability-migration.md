# march_doc supports checked capabilities

The stdlib reference generator now declares its launch grant with `needs` and
unwraps checked capability results while preserving its filesystem and process
error handling. Its option parser also scans past consecutive flags so
`forge doc --stdlib --try-it -o DIRECTORY` uses the requested output directory.
[march_doc PR #8](https://github.com/march-language/march_doc/pull/8)

The release verification run regenerated all 141 stdlib module pages from the
generator's default branch and matched the committed reference.
[Stdlib docs smoke](https://github.com/march-language/march/actions/runs/46301487053/job/141467212156)
