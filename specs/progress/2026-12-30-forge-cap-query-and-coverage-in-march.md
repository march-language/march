# `forge cap query` and `forge cap coverage` in March

2026-12-30. Part of round 5a of `specs/plans/2026-12-30-forge-in-march-plan.md`.

Both commands read the syntax of the source files and nothing else. The reading moved
from `forge/lib/cmd_cap.ml` to the compiler's library (`lib/caps/cap_scan.ml`), and
`march cap-scan` prints it. The March program (`forge/march/cmd_cap.march`) finds the
files, prints the summary, and works out which capabilities a test reaches. forge's own
fallback uses the same library.

`forge cap query --dir FILE` ended with an internal error. It says that there are no
source files there now.

`forge cap query --dir stdlib` made the compiler print 770 KB, and `Process.run` hung:
`2026-12-30-process-run-large-output.md`.

Test: `forge/test/test_forge_march.ml` ("forge cap query and coverage print the same from
both"), also with a compiler that has no `march cap-scan`. The two print the same for
`stdlib`, `examples`, `forge/march`, `bench` and `test` of this repository, and so did
forge before the reading moved.
