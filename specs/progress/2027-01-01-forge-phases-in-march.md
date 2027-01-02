# `forge phases` in March

2027-01-01. From phase 1 of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/cmd_phases.march` serves the phase viewer and `march-phases/phases.json` on 127.0.0.1. forge passes the page
as a file. The OCaml server stays for a forge without the March program.

- It gives a connection two seconds to ask for something. The OCaml one waits for good, and serves one connection at a
  time, so a browser's spare connection could block the page.
- A port that cannot be used is one message now, in both: `cannot listen on port N: is it in use?`. The OCaml one ended
  with an exception when the reason was another one (a port below 1024).

Test: `test_phases_agrees` in `forge/test/test_forge_march.ml` sends the same requests to both, with no phases.json and
with one of 9 MB, presses Ctrl-C, looks for files left behind, and checks that another address of the machine is refused.
