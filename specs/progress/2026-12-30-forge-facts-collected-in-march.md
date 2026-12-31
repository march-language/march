# `forge facts` collects the project's facts in March

2026-12-30. From `specs/plans/2026-12-30-forge-in-march-plan.md`.

The rules over the facts were March from the start. What fed them was OCaml: run
`march facts` on the project's files, and add which package each module is in.
That is `forge/march/project_facts.march` (`ForgeProjectFacts`) now, for `forge
facts` alone, `--rules`, `--why-cap` and `--actors`.

It also finishes `forge check` for a project with a rules.dl. forge used to
prepare such a project itself, start the program to check the files, and then
collect the facts and start it again for the rules. It starts it once.

`forge impact` and `forge audit --paths` still collect in OCaml.

Test: `forge/test/test_forge_march.ml`, "forge facts collects the same from both";
the rules are tested in `forge/test/test_facts.ml`.
