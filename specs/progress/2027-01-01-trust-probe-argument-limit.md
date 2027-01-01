# `--proof-diagnostics-json`: `trusted_dependencies` was `null` once the stdlib had 3972 trusted items

**Fixed:** 2027-01-01. `bin/proof_diagnostics.ml`, `bin/main.ml`.

## What was wrong

`march --check --proof-diagnostics-json` says, for each proved obligation, which trusted
declarations its proof needs (`trusted_dependencies`). It finds them by running the check
again with some of them withheld: `march --proof-trust-probe ID,ID,... FILE`. The ids went in
ONE command-line argument. Linux holds one argument to 128 KiB (`MAX_ARG_STRLEN`), an id is 33
bytes with its comma, and every standard-library lemma the manifest vouches for is one id.

At 3972 ids the `execve` fails with `E2BIG`. `run_trust_probe` read that as "no answer", so
every row's `trusted_dependencies` became `null`, with no message. The stdlib had 3966 such
items: six lemmas from the limit. The `Map` laws of
`2027-01-01-map-remove-entries-merge.md` made it 4017, and `business-workflow` case 6
("approval proof attribution follows opaque contracts") failed for a program that does not
use `Map`.

Measured with `strace -f -e trace=execve`: the argument was 130,877 bytes before and 132,560
after, and the second `execve` returned `E2BIG`.

## The fix

A list longer than 32 KiB goes in a temporary file, and the probe is started with
`--proof-trust-probe @FILE`. The option reads the same comma-separated list from the file. A
file that cannot be read stops the probe (exit 2) instead of being taken for an id. This is
the driver's plumbing: no rule of the checker changed.

## Tests

`business-workflow` case 6 is the real case (about 4000 ids) and was red before the fix. A new
case, "a trust probe reads a list of ids too long for one argument from a file", does not
depend on how many lemmas the library has: 5000 ids (165 KiB) in a file give a report, and
`@no-such-file.txt` gives none. Both were run against the old driver and fail there.

## After the merge with main (2027-01-01)

`main` got its own fix for the same limit with the merge train (#1799): `--proof-trust-probe`
always takes a file of ids, one per line. On the merge this branch took main's
`bin/proof_diagnostics.ml` and `bin/main.ml` and dropped the `@FILE` form described above. The
test case added here stays, adapted to main's flag.

