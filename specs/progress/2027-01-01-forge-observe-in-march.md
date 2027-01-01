# `forge observe REQUEST`, `top`, `status` and `diagnose` run in March

2027-01-01. The first round of phase 7 of `specs/plans/2026-12-30-forge-in-march-plan.md`. It came before the rest of phase 6
because these commands ask a node something and print the answer; only a trace changes anything there.

Moved (`forge/march/`): `observe_client` (one request to a node's observe socket, on this machine or through `ssh -N -L`),
`diagnose`, `cmd_observe`, `observe_debug` (the requests signed with the deploy key) and `signing_key`. forge runs them as
`forge-march observe`, `top`, `status` and `diagnose`. Still OCaml: the interactive view, `--panel`, the crash dumps, and
`status` in a project with a `topology.toml`. The key goes from its file to the program and nowhere else: not into an
argument or an environment.

They needed `Socket.connect_unix` (`specs/progress/2027-01-01-socket-connect-unix.md`) and JSON whose numbers print as they
did before. `Json` makes every number a Float, so `json_exact.march` marks each number in the text before `Json.parse` reads
it. `float_text.march` prints a float the way Yojson does: C's `%.16g`, or `%.17g` when 16 digits read back as another float.
The shortest text that reads back as the same float, which `Json.number_to_string` gives, is another one for about one float
in 150, so the digits are worked out with `BigInt`.

The comparison found a bug in the OCaml code: a character that is not base64 in the key file ended forge with an uncaught
exception (`Cmd_hot_reload.b64_decode_raw`; `Ed25519.pk_of_base64` had the same). Both now say the text is not base64.

One difference stays. When a reply is not JSON, the message ends in the March parser's words, not Yojson's.

Tests: `forge/test/test_observe_march.ml` runs every case with the OCaml code and with the program, against a stand-in node
on a local socket and a stand-in `ssh`, and compares what is printed, the exit status, the `--dump` file, the requests the
node was sent and how ssh was called. It has the errors, hosts from forge.toml, the `diagnose` fixtures, 120 random nodes
(each finding has to come up at least five times) and a reply full of odd numbers and texts. For a signed request the test
checks the signature with forge's own ed25519 code, that no nonce comes twice, and the time it is valid.
