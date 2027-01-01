# `forge impact` collects its facts in March

2026-12-30. Follows `2026-12-30-forge-facts-collected-in-march.md`.

The rules and the report of `forge impact` were in March from the start. Getting the
other version of the dependency and typechecking the project with it was OCaml. That is
`forge/march/cmd_impact.march` (`ForgeCmdImpact`) now, and `forge/lib/cmd_impact.ml` is
one call. There is no OCaml fallback: the comparison never had one.

The project is typechecked with the other version by changing where the library path
looks for that one package: `swap` in `FpWorld` (`forge/march/project.march`). The same
parameter is gone from `forge/lib/cmd_build.ml`, which had no other user of it.

Test: `forge/test/test_impact.ml` as before, and a new case in
`forge/test/test_forge_march.ml` for what it does not cover: releases from a registry
(newest, by name, retired, unknown, damaged, cached), offline, and a version that needs
a package the project does not have. The old forge gave the same output on these 17
cases, but for an unknown key in a manifest: it was reported twice and is reported once.
