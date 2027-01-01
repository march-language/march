# The trust probe takes its ids from a file

`--proof-diagnostics-json` finds which trusted declarations a proof needs by running the compiler
again with some of them withheld (`bin/proof_diagnostics.ml`, `run_trust_probe`). The ids of the ones
to keep were one comma-separated argument: 33 bytes for each stdlib lemma of `stdlib/lemmas.verified`.

Linux refuses a single argument over 128 KiB (`MAX_ARG_STRLEN`; `getconf ARG_MAX` is the larger limit
for the whole command line). 3,824 lemmas fit. The 4,029 after the `Authority`, JS/CSS escaper and
`Map` laws came together did not: `create_process` failed with `E2BIG`, the probe had no answer, and
every `trusted_dependencies` was `null`. Each of those changes alone was under the limit.

The ids now go through a temporary file, one per line, and `--proof-trust-probe` (internal) takes its
path.

Test: `business-workflow`, "approval proof attribution follows opaque contracts and omits an unused
assumption". It failed on the merged tree before this change. It covers the limit for as long as the
manifest holds more than about 3,970 lemmas.
