# `forge observe REQUEST`, `top`, `status` and `diagnose` run in March

2027-01-01. The first round of phase 7 of `specs/plans/2026-12-30-forge-in-march-plan.md`. It came before the rest of phase 6
because these commands only read: they ask a node something and print the answer.

Moved (`forge/march/`): `observe_client` (one request to a node's observe socket, on this machine or through `ssh -N -L`),
`diagnose`, and `cmd_observe`. forge runs them as `forge-march observe`, `top`, `status` and `diagnose`. Still OCaml: requests
that are signed with the deploy key, the interactive view, `--panel`, the crash dumps, and `status` in a project with a
`topology.toml`.

They needed `Socket.connect_unix` (`specs/progress/2027-01-01-socket-connect-unix.md`) and JSON whose numbers print as they
did before. `Json` makes every number a Float, so `json_exact.march` marks each number in the text before `Json.parse` reads
it. `float_text.march` prints a float the way Yojson does: C's `%.16g`, or `%.17g` when 16 digits read back as another float.
The shortest text that reads back as the same float, which `Json.number_to_string` gives, is another one for about one float
in 150, so the digits are worked out with `BigInt`.

One difference stays. When a reply is not JSON, the message ends in the March parser's words, not Yojson's.

Tests: `forge/test/test_observe_march.ml` runs every case with the OCaml code and with the program, against a stand-in node
on a local socket and a stand-in `ssh`, and compares what is printed, the exit status, the `--dump` file, the requests the
node was sent and how ssh was called. It has the errors, hosts from forge.toml, the `diagnose` fixtures, 120 random nodes
(each finding has to come up at least five times) and a reply full of odd numbers and texts.
