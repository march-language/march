# `forge hot-reload keygen`, `show-pubkey`, `use-key` and `init` run in March

2027-01-01. Part of phase 6 of `specs/plans/2026-12-30-forge-in-march-plan.md`: the commands of `forge/lib/cmd_hot_reload.ml`.
`forge hot-reload status`, `check` and `migrate-msg-stub` are in `cmd_deploy_hot.ml` and stay in OCaml for now.

Moved (`forge/march/`): `cmd_hot_reload`, and the key files into `signing_key`, which `forge observe` reads the key with.

Three things changed in both versions:

- The secret key file was written first and closed to other users afterwards. It is now empty until it is closed. The OCaml
  code makes the file with mode 600; the stdlib cannot set a mode, so March runs `mkdir -m 700` and `chmod`.
- An empty key file ended forge with an uncaught exception. It is now "too short".
- `init` sorted by the number of commits alone, so ties came out in the order of a hash table. They are now by name.

Tests: `forge/test/test_hot_reload_march.ml` runs each step with both versions, each in a home of its own. It checks that the
printed public key is the one of the saved secret key, that the key signs, and the modes of the files, and compares the rest.
