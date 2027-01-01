# doc-lint's Check G failed at random under load

`scripts/check-docs.sh` looked each error page's slug up with `echo "$consts" | grep -qx "$slug"`
under `set -o pipefail`. `grep -q` exits at its first match. The list of codes had grown past 4096
bytes, so bash writes it in two pieces, and the second write could find the pipe closed. The
pipeline then failed with SIGPIPE and a page that does name a code was reported as `UNKNOWN PAGE`.

Measured on a busy machine: 1 false miss in 1500 lookups, and a run makes 116 of them. With a
here-string, as Check E already had: 0 in 1500.
