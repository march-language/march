# Moving the rest of forge to March

**Date:** 2026-12-30, at `main` = `254d61cd`.
**Status:** proposed. Three decisions in §3.
**Builds on:** `forge/march/README.md` (how a module moves, and what has moved).

## 1. Where things stand

Line counts are for `forge/lib/*.ml` (33,204 lines) unless noted.

| Part | OCaml lines |
|---|---|
| Moved: the OCaml copy is only a fallback | 2,941 |
| Partly moved: `cmd_build`, `cmd_test`, `cmd_run`, `cmd_audit`, `cmd_facts`, `cmd_impact`, `toolchain` | 4,816 |
| Not moved | 25,447 |
| The command line, `forge/bin/main.ml` | 2,852 |

Deploy, cluster and observe are 11,767 of the 25,447 lines, nearly half.

What decides the order is what each command depends on:

- **The dependency check blocks the most.** `build`, `check`, `run`, `test`,
  `interactive` and `bench` start in OCaml because the check that every
  installed dependency matches `forge.lock` (`Cmd_build.deps_preflight`) is
  OCaml. `query`, `fix`, `refine`, `install` and `notebook` need it too.
- **`outdated` is not a small first step.** It needs the tarball cache, the
  package hash, the download code and the audit comparison. The same modules
  are under the dependency check, so they come first.
- **The registry client is already March** (`forge/tasks/forge_registry.march`,
  888 lines). The OCaml part starts it and reads its answers.
- **Six commands need the compiler's parser or rules:** `lint`, `format`,
  `refactor`, `search`, `refine`, `ffi gen-c`. So do `cap query`, the public
  API comparison behind `publish`, and the topology checks.

## 2. Rules for every round

These are the ones that worked so far.

1. One round moves one group of commands: one branch, one pull request.
2. The OCaml code stays as the fallback. The test runs both on the same inputs
   and compares stdout, stderr, exit status and every file written.
3. Break the March code on purpose and see the test fail before trusting it.
4. Run every case of `test_forge_march`, not only the new one.
5. A missing stdlib function is its own pull request, merged first.
6. Forge can run with an older pinned compiler. A March command that asks
   `march` something new needs an answer for "this compiler cannot say" (exit
   3, then the OCaml code), as `forge audit` has.

New comparison cases must not go to CI's `forge` job as it is: that job has
been within ten minutes of its limit. Before phase 3, split it (see
`specs/todos/2026-11-24-ci-forge-shard-errors-suite-one-process.md`).

## 3. Decisions needed

**D1. How do parser-based commands get at the syntax tree?**

- *Ask the compiler* (recommended). Add a `march` command that prints the
  answer, as `march caps --declared` does for the audit. The rules stay in one
  place. `lib/refactor` is shared with the language server, so porting it
  would leave two copies for good.
- *Use the March parser in #1697.* `forge format` in that pull request already
  runs on it. It fits code that only forge uses (`ffi gen-c`, the public API
  comparison). It conflicts with `main` today and is 19,000 lines.

Recommendation: ask the compiler for `lint`, `refactor`, `search`, `refine`
and `cap query`. Leave `format` to #1697. Decide `ffi gen-c` and the API
comparison when #1697 has landed or been dropped. No phase below waits for it.

Changed 2026-12-31: #1697 has landed, and `lint` runs its rules in March on the
March parser. The OCaml copy stays while forge needs a fallback.

**D2. Does deploy move at all?** *Decided 2027-01-01 by the owner: yes, phases 6 and 7 go ahead.* They are 11,767 lines. They
sign code, change running servers and depend on hashes that must match the compiler's. A mistake there costs more than in
any other command, so each step is planned in March and compared with OCaml before March carries anything out.

**D3. Who reads the command line?** OCaml does today, with `cmdliner`, which
also makes `--help` and shell completions. Recommendation: keep it until the
last phase. Moving it earlier changes help text for no gain.

**D4. Who may read the stored API key?** `forge login` keeps the key in the macOS
Keychain, in an entry whose access rule names the `forge` binary alone, so that
any other program that asks for it makes macOS ask the user
(`forge/lib/credential_store.ml`). `forge-march` is another program. To move
`login`, `logout`, `publish` or `retire`, either it gets access too, which lets
one more program read the key, or it asks `forge` for each request that needs
the key. Recommendation: leave these four in OCaml. They are 576 lines, change
rarely, and nobody sees a difference.

## 4. Phases

A "round" is one pull request. Sizes are OCaml lines to port, without tests.

### Phase 1: small commands (790 lines, 2 rounds)

| Round | Commands | Notes |
|---|---|---|
| 1a | `watch`, `phases`, `doc`, `release tag` | **Done** (`specs/progress/2026-12-30-forge-watch-release-tag-and-compiled-runs-in-march.md`, `specs/progress/2027-01-01-forge-phases-in-march.md`) |
| 1b | `fix`, `query` (**done**, `specs/progress/2026-12-30-forge-fix-and-query-in-march.md`) | `fix` reads `march --check-json` and edits files, so compare the edited trees. |

**Done when** each has a comparison case. For `phases`, compare the HTTP
responses; for `watch`, a file change must trigger one rerun.

### Phase 2: the dependency check (1,027 lines and the check itself, 2 rounds)

The most useful phase: it completes commands that are now half moved.

| Round | Moves |
|---|---|
| 2a | The package hash, the archive cache, `offline_deps`, `dep_refetch` and `deps_preflight`, used by `forge check` (**done**, `specs/progress/2026-12-30-forge-dependency-check-in-march.md`) |
| 2b | The other five commands use it when the project has no FFI section (**done**, `specs/progress/2026-12-30-forge-dependency-check-for-five-commands.md`) |

Downloading an archive needs the registry client, so that one case went back
to the OCaml code until round 3a.

The package hash must equal the OCaml one byte for byte: a different hash makes
every lockfile look corrupt. Compare it on generated trees with links, odd file
names, empty directories and executable bits, and on real packages.

**Done when** `forge check` starts no OCaml code after reading the command
line, and a changed, missing or half-extracted dependency gives the same
message from both.

### Phase 3: registry and dependencies (5,537 lines, 7 rounds)

| Round | Commands | Notes |
|---|---|---|
| 3a | `outdated` | Also moves the registry reader and the archive downloads (**done**, `specs/progress/2026-12-30-forge-outdated-in-march.md`). |
| 3b | the version solver | A pure function (**done**, `specs/progress/2026-12-30-forge-version-solver-in-march.md`). |
| 3c | `deps`, `deps update` | (**done**, `specs/progress/2026-12-30-forge-deps-in-march.md`) |
| 3d | `add` and the capability gate of `add` and `deps` | (**done**, `specs/progress/2026-12-30-forge-add-in-march.md`) |
| 3d2 | `toolchain install`, `use`, `list --remote`, `upgrade` | (**done**, `specs/progress/2026-12-30-forge-toolchain-install-and-archives-in-march.md`). Installing one before a build came later, with the start of `build`. `install <project>` (`cmd_install.ml`) is not a command: nothing calls that module. |
| 3e | the archive commands | (**done**, same note). Running a tool's task, `doc` and `notebook` followed (**done**, `specs/progress/2026-12-30-forge-tasks-doc-and-notebook-in-march.md`). |
| 3f | `login`, `logout` | See D4: not started. |
| 3g | `publish`, `retire`, `audit --release` | They read the stored key, see D4. `publish` compares public APIs, see D1. |

The registry client stays a separate program. It needs OpenSSL, and
`forge-march` is shipped as one file that needs nothing installed.

**Secrets:** an API key must never be in a command line or in another
program's environment. It goes to the client on stdin today. Test that.

### Phase 4: commands that ask the compiler (1,828 lines, 4 rounds)

`format` (121 lines) is in #1697 and not counted.

| Round | Commands | New compiler command |
|---|---|---|
| 4a | `lint` (**done**, `specs/progress/2026-12-27-forge-lint-in-march.md`) | the rules run in March on the March parser; `march lint-types` answers for the two that need types |
| 4b | `refactor` (`rename`, `move`, `replace`, `fix`, `bundle`; **done**, `specs/progress/2026-12-30-forge-search-and-refactor-in-march.md`) | `march refactor`: change the files, one line for each |
| 4c | `search` (**done**, same note) | `march search`: answer the query, over the directories forge names |
| 4d | `refine` (**done**, `specs/progress/2026-12-30-forge-refine-in-march.md`), `ffi add-rust` (**done**, `specs/progress/2026-12-30-forge-ffi-add-rust-in-march.md`), `ffi gen-c` | `march refine-edit`: write a proposal into a file; D1 for `gen-c` |

The FFI build step (native sources and Rust crates) moved out of
`cmd_build.ml` early (**done**, `specs/progress/2026-12-30-forge-ffi-step-in-march.md`),
which finished `run`, `test`, `interactive`, `bench` and `query` for projects
with an FFI section. `build` followed (**done**,
`specs/progress/2026-12-30-forge-build-starts-in-march.md`): only the search for
zig comes before the March program.

### Phase 5: capabilities, topology, release bundles (4,265 lines, 5 rounds)

| Round | Moves |
|---|---|
| 5a | `cap query`, `cap coverage` (**done**, `specs/progress/2026-12-30-forge-cap-query-and-coverage-in-march.md`), `cap inspect`, `cap run` (**done**, `specs/progress/2027-01-01-forge-cap-inspect-and-run-in-march.md`) |
| 5b | reading and checking `topology.toml` (1,524 lines, mostly pure). Reading is **done** (`specs/progress/2026-12-30-forge-topology-reader-in-march.md`). The check is **done** too, with 5c, and so is the one that a build and a run start with (`specs/progress/2026-12-31-forge-build-checks-the-topology-in-march.md`) |
| 5c | `topology check`, `export`, `gen` (**done**, `specs/progress/2026-12-31-forge-topology-commands-in-march.md`) |
| 5d | running a topology app: what to build and start is **done** (`specs/progress/2026-12-31-forge-run-plans-a-topology-app-in-march.md`). Starting, watching and stopping the processes needs process groups and signals, which March does not have, and stays in OCaml (`run --compiled` is **done**) |
| 5e | `release build` (**done**, `specs/progress/2026-12-31-forge-release-build-in-march.md`) |

**Done when** every command a developer runs on their own machine is March.
This is the natural place to stop and look at D2.

### Phase 6: deploy and cluster (9,792 lines, about 9 rounds)

`forge deploy --plan` is **done** for the ssh backend, with `schema_diff`, the protocol
split and the topology diff (`specs/progress/2027-01-01-forge-deploy-plan-in-march.md`).

`forge hot-reload keygen`, `show-pubkey`, `use-key` and `init` are **done**
(`specs/progress/2027-01-01-forge-hot-reload-keys-in-march.md`). `status` is done
too (`specs/progress/2027-01-02-forge-hot-reload-status-in-march.md`). `check` and
`migrate-msg-stub` are part of `cmd_deploy_hot.ml` and move with `deploy hot`.
`forge cluster keygen`, `cert` and `revoke` are **done** too, without `--deliver`, which sends a
release (`specs/progress/2027-01-02-forge-cluster-certificates-in-march.md`).
`forge host init` is **done** (`specs/progress/2027-01-02-forge-host-init-in-march.md`).
`forge topology status`, the reading half of the reconciler, is **done**
(`specs/progress/2027-01-02-forge-topology-status-in-march.md`).

Order, each on top of the one before: `schema_diff` and the deploy plan (both
pure); hosts and ssh; `hot-reload`; `cluster`; `deploy hot` (3,457 lines, at
least two rounds); the reconciler; `host init`; `deploy`.

Until each is proved, let the March code only *plan*: compare its plan with the
OCaml plan, and let OCaml carry it out.

### Phase 7: observe (1,975 lines, 2 rounds)

`observe REQUEST`, `top`, `diagnose` and `status` are **done**
(`specs/progress/2027-01-01-forge-observe-in-march.md`), signed requests included. Left: `shell`, `rpc`, the panels, the crash dumps and the full-screen view.

`status`, `top`, `diagnose`, `shell` and `rpc` first. `observe`, a full-screen
terminal program, last: March has no terminal library for it.

### Phase 8: the command line, and removing the OCaml code (2 rounds)

1. `forge/bin/main.ml` moves: options, `--help`, completions. If deploy stays
   in OCaml, this becomes a small March `forge` that hands those commands over.
2. The fallbacks go. This has to wait until every way of installing forge
   includes the March program. Release downloads do; `opam` does not.

## 5. Stdlib gaps

A search of the builtins found none of these. Each is a small pull request
before the round that needs it.

| Missing | First needed by | Until then |
|---|---|---|
| Set a file's permissions | 2a, 3d | run `chmod` |
| Run a program with a time limit, and stop everything it started | 3a | check whether `Process.kill` is enough |
| Is the output a terminal; read a line without showing it | 3f | none |
| Lock a file | 6 | none |
| BLAKE3 | 6 | ask the compiler for the hash |
| Raw keyboard input and window size | 7 | none |

## 6. Size

33 rounds in all: 20 in phases 1 to 5, about 11 in phases 6 and 7, and 2
in phase 8.

The ten rounds from #1674 to #1736 took a little over four days, 25 to 29
December, much of it waiting for CI. At that rate phases 1 to 5 are eight to
nine days. Treat that as a guess: rounds 3c and 5b are larger than most of the
earlier ones.

## 7. Risks

- **Two copies drift.** While a fallback exists, each change to a moved command
  is made twice. The comparison tests catch it only where they have a case.
- **Wrong lockfile or package hash.** Covered by the comparisons in phase 2,
  which is why nothing in phase 3 starts before it.
- **CI time.** See §2.
- **Commands with no comparison** (a password prompt, a full-screen display)
  need tests of their own kind. Write those against the OCaml code first.
