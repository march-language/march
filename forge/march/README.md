# forge in March

forge is an OCaml program (`forge/bin`, `forge/lib`). The goal is a forge
written largely in March. This directory holds the parts that have moved.

## How a module moves

1. Port the OCaml module to a March module here. Keep it pure where the OCaml
   one is pure: take the outside world as arguments.
2. Add its questions to `forge/test/test_forge_march.ml`. That test asks the
   OCaml module and the March module the same questions on generated inputs
   and compares the answers line by line. Break the March module on purpose
   and see the test fail before trusting it.
3. Give the command to the March program: a case in `forge.march`, and a
   `March_program.run_or` call where `forge/bin/main.ml` runs the command.
4. The OCaml module stays as the fallback until forge always ships with the
   March program. A change to one is a change to both.

## What is here

| March | Ports | Module |
|---|---|---|
| `deptree.march` | `forge/lib/deptree.ml` | `ForgeDeptree`: the dependency tree as text; the paths from the root to a package |
| `depgraph.march` | nothing (the OCaml module and its Datalog engine were removed) | `ForgeDepgraph`: reachable packages, packages on a cycle, paths and a proof, on `stdlib/datalog.march` |
| `toml.march` | `forge/lib/toml.ml` | `ForgeToml`: forge's own reader for `forge.toml`, with the line of every section and key |
| `text.march` | (OCaml's `%S`, `int_of_string_opt`, `String.compare`, `String.split_on_char`) | `ForgeText`: text read and written the way OCaml's standard library does it |
| `semver.march` | `forge/lib/resolver_version.ml`, the bump in `versioning.ml` | `ForgeVersion`: a version: read, print, compare, bump |
| `constraint.march` | `forge/lib/resolver_constraint.ml` | `ForgeConstraint`: a constraint on a version: read, print, test a version against it |
| `solver.march` | `solve` in `forge/lib/resolver_pubgrub.ml`, the in-memory index in `resolver_registry.ml` | `ForgeSolver`: choose one version of every package, or say what stands in the way. `forge deps` uses it |
| `lockfile.march` | `forge/lib/resolver_lockfile.ml` | `ForgeLockfile`: forge.lock: its text to entries and back, the manifest hash, the format, the toolchain, drift |
| `toolchain.march` | the local part of `forge/lib/toolchain.ml` | `ForgeToolchain`: the `.march-version` pin, the active toolchain, the `march` constraint, and `forge toolchain list`, `which`, `pin`, `uninstall` |
| `toolchain_install.march` | the network part of `forge/lib/toolchain.ml` | `ForgeToolchainInstall`: `forge toolchain install`, `use`, `list --remote` and `forge upgrade`: find a release on GitHub, check its checksum, put it in place, make it the active one |
| `cmd_archive.march` | `forge/lib/cmd_archive.ml` and the registry in `archive_store.ml` | `ForgeCmdArchive`: tools for every project: `forge install NAME@SOURCE`, `uninstall`, `archives`, `update`, `verify` |
| `project_facts.march` | the first half of `forge/lib/cmd_facts.ml`, the rules step of `cmd_check.ml` | `ForgeProjectFacts`: collect the project's facts (`march facts`, and which package each module is in) for `forge facts`, and run a project's rules.dl after `forge check` |
| `cmd_refine.march` | `forge/lib/cmd_refine.ml` | `ForgeCmdRefine`: `forge refine`: ask the compiler for refinement types, report, have it write them (`march refine-edit`, `lib/refactor/refine_apply.ml`), and `--infer` over the whole project |
| `cmd_ffi.march` | `add_rust` in `forge/lib/cmd_ffi.ml` | `ForgeCmdFfi`: `forge ffi add-rust`: write a Rust crate to start a binding from. `forge ffi gen-c` works on the syntax tree and is OCaml |
| `cmd_cap.march` | the first half of `forge/lib/cmd_cap.ml` | `ForgeCmdCap`: `forge cap query` and `forge cap coverage`: have the compiler read the files (`march cap-scan`, `lib/caps/cap_scan.ml`), print the declarations, or work out which capabilities a test reaches |
| `cap_binary.march` | the second half of `forge/lib/cmd_cap.ml` | `ForgeCapBinary`: `forge cap inspect` and `forge cap run` |
| `cap_sandbox.march` | `forge/lib/cap_sandbox.ml` | `ForgeCapSandbox`: the profile (macOS) or the flags (Linux) of the sandbox a program runs in |
| `cmd_search.march` | `forge/lib/cmd_search.ml` | `ForgeCmdSearch`: `forge search`: find the directories of the dependencies, have the compiler search them (`march search`, `lib/search/search_cli.ml`) |
| `cmd_refactor.march` | `forge/lib/cmd_refactor.ml` | `ForgeCmdRefactor`: `forge refactor`: have the compiler change the files (`march refactor`, `lib/refactor/refactor_cli.ml`), report |
| `cmd_watch.march` | `forge/lib/cmd_watch.ml`, `watcher.ml` | `ForgeCmdWatch`: `forge watch`: build, test or run again when a source file changes |
| `cmd_release.march` | `forge/lib/cmd_release.ml` | `ForgeCmdRelease`: `forge release tag`: clean tree, build, tests, new version, tag |
| `cmd_release_build.march` | `build_here` in `forge/lib/cmd_release_build.ml` | `ForgeCmdReleaseBuild`: `forge release build`: the program, its launcher, its settings, and the tarball |
| `deploy_plan.march`, `deploy_plan_text.march` | `classify` and `render` in `forge/lib/deploy_plan.ml` | `ForgeDeployPlan`, `ForgeDeployPlanText`: what a deploy does to each pool and why, and the plan as `forge deploy --plan` prints it |
| `cmd_deploy_plan.march` | the reading half of `gather` in `forge/lib/cmd_deploy.ml` | `ForgeCmdDeployPlan`: read what was deployed and what was built, print the plan |
| `cmd_observe.march` | `run`, `run_top`, `run_status` and `run_diagnose` in `forge/lib/cmd_observe.ml` | `ForgeCmdObserve`: `forge observe REQUEST`, `forge top`, `forge status`, `forge diagnose` |
| `observe_client.march` | `query` in `forge/lib/observe_client.ml` | `ForgeObserve`: one request to a node's observe socket, here or through ssh, and its reply |
| `observe_debug.march` | `debug_request` in `forge/lib/cmd_observe.ml`, `signed_request` in `observe_client.ml` | `ForgeObserveDebug`: the requests signed with the deploy key, and what a node's refusal means |
| `signing_key.march` | the key files in `forge/lib/cmd_hot_reload.ml` | `ForgeSigningKey`: make, keep and read `~/.march/ed25519_secret.key`, sign a text |
| `host_init.march` | `forge/lib/host_init.ml`, `host_layout.ml`, the host records and script pieces of `reconcile.ml` | `ForgeHostInit`: `forge host init`: one script for each host, and what forge keeps about them |
| `remote.march` | `exec` in `forge/lib/remote.ml`, the tunnel in `cmd_deploy_hot.ml` | `ForgeRemote`: run a script on a host through ssh, or reach a socket there |
| `reload_client.march` | the reading half of the reload protocol in `forge/lib/cmd_deploy_hot.ml` | `ForgeReload`: the functions, epochs, patches and slots a node's reload server reports |
| `topology_status.march` | `status_nodes` and `render_status` in `forge/lib/reconcile.ml` | `ForgeTopologyStatus`: `forge topology status`, and the node report of `forge status` in a topology app |
| `reload_status.march` | `run_status` in `forge/lib/cmd_deploy_hot.ml` | `ForgeReloadStatus`: `forge hot-reload status` |
| `cmd_cluster.march` | `run_keygen`, `run_cert` and `run_revoke` in `forge/lib/cmd_cluster.ml` | `ForgeCmdCluster`: `forge cluster keygen`, `cert` and `revoke`, without `--deliver` |
| `cmd_hot_reload.march` | the rest of `forge/lib/cmd_hot_reload.ml` | `ForgeCmdHotReload`: `forge hot-reload keygen`, `show-pubkey`, `use-key`, `init` |
| `diagnose.march` | `forge/lib/diagnose.ml` | `ForgeDiagnose`: what two snapshots of a node show, and the `march.diagnose/1` envelope |
| `json_exact.march`, `float_text.march` | Yojson's reader, and its way to print a float | `ForgeJsonExact`, `ForgeFloatText`: JSON whose numbers print as OCaml forge prints them |
| `hcr_manifest.march` | the rules about manifests in `forge/lib/cmd_deploy_hot.ml` | `ForgeManifest`: a patch's `.hcr_manifest`: read it, which functions a patch can deliver, what one deploy activates, new capabilities |
| `schema_diff.march` | the half of `forge/lib/schema_diff.ml` the plan uses | `ForgeSchemaDiff`: how an actor's state and messages changed between two builds |
| `protocol_versions.march` | `compare_versions` in `lib/desugar/desugar_endpoints.ml`, `forge/lib/protocol_split.ml` | `ForgeProtocols`: read a protocol's recorded version; may two versions talk to each other |
| `topology_digest.march` | `read_digest` in `forge/lib/topology.ml`, `diff_topologies` in `forge/lib/reconcile.ml` | `ForgeTopologyDigest`: read `.forge/topology.json`; what changed between two topologies |
| `json_read.march` | (Yojson's `Util`) | `ForgeJsonRead`: what a JSON object holds under a key |
| `cmd_phases.march` | `forge/lib/cmd_phases.ml` | `ForgeCmdPhases`: `forge phases`: the phase viewer, served to a browser on this machine |
| `tasks.march` | `find_task` and `run_task` in `forge/lib/archive_store.ml`, `forge/lib/cmd_doc.ml` | `ForgeTasks`: `forge TOOL.TASK`: find the task in the project, its deps/ or an installed tool, work out its library path, run it; `forge doc` is march_doc's task |
| `cmd_notebook.march` | `forge/lib/cmd_notebook.ml` | `ForgeCmdNotebook`: `forge notebook`: render to HTML with `forge/tasks/notebook.march` (forge writes that program to a file), or serve with the tool Scroll |
| `project.march` | `forge/lib/project.ml` | `ForgeProject`: every field of a project, every check that rejects a manifest, the unknown-key warnings, the grant a project gives a dependency, the entry file, and where an installed dependency lives, with and without a lockfile |
| `build_paths.march` | the first third of `forge/lib/cmd_build.ml` | `ForgeBuildPaths`: what a build hands the compiler: the library path (the project's lib/, every dependency's, walked level by level), the dependency-grants file, and the shell prefix with both |
| `deps_check.march` | `deps_preflight` in `cmd_build.ml`, `offline_deps.ml`, `dep_refetch.ml`, `tarball_cache.ml`, the hash in `resolver_cas_package.ml` | `ForgeDepsCheck`: are the installed dependencies the ones forge.lock names: hash each, fetch one that does not match again, and offline restore one from its archive |
| `archives.march` | `forge/lib/tarball_cache.ml` and the extract command | `ForgeArchives`: the archive cache under `~/.march/cas/tarballs`: look one up by its checksum, store one, unpack one |
| `registry.march` | the reading half of `forge/lib/registry_query.ml`, the downloads in `dep_refetch.ml` | `ForgeRegistry`: run the registry client, many requests in one run, a package's versions, an archive checked against its checksum |
| `cmd_outdated.march` | `forge/lib/cmd_outdated.ml`, `inferred_caps_of_tree` in `cmd_audit.ml` | `ForgeCmdOutdated`: `forge outdated`: the table: the newest version of each registry dependency, and what an upgrade would newly be allowed to do. The report under it is `outdated.march` |
| `cmd_deps.march` | `forge/lib/cmd_deps.ml` | `ForgeCmdDeps`: `forge deps`, with `--offline`, and `deps update`: install path and git dependencies level by level, choose and install registry packages, write forge.lock |
| `cmd_add.march` | `forge/lib/cmd_add.ml` | `ForgeCmdAdd`: `forge add`: the new line in forge.toml, then `forge deps` and the gate |
| `dep_change.march` | `deps_with_gate` in `forge/lib/cmd_audit.ml`, the end of `cmd_add.ml`, `cmd_audit_paths.ml` | `ForgeDepChange`: `forge deps` and `forge add` from start to end: install, ask the gate, show or record the calls, put the files back; `forge audit --paths` and the calls of `forge audit --record` |
| `gate.march` | `gate_dependency_change` and `update_baseline` in `forge/lib/cmd_audit.ml` | `ForgeGate`: what the packages a change brought in ask for, against forge.caps.lock |
| `check.march` | `forge/lib/cmd_check.ml`, `check_all` and its cache in `cmd_build.ml`, `compiler_identity.ml` | `ForgeCheck`: `forge check`: the dependency check, then one `march check` over the project's files, the check cache, the count of errors and warnings, the summary line |
| `ffi.march` | `ffi_flags_full` and `ffi_query_flags` in `forge/lib/cmd_build.ml` | `ForgeFfi`: the compiler flags for a project's C files, link flags and Rust crates, and for those of the dependencies it names; it runs `cargo` |
| `cmd_run.march` | `forge/lib/cmd_compile.ml`, the interpreted run in `forge/lib/cmd_run.ml` | `ForgeCmdRun`: `forge compile FILE`, and `forge run` through the interpreter after forge's own preparation |
| `prepare.march` | `run_preprocessors`, `ensure_js_deps`, `protocol_flags` and the first checks of `build` in `forge/lib/cmd_build.ml` | `ForgePrepare`: what comes before a compile: is the lockfile fresh (`--frozen`), does the toolchain suit the project, is it installed, the preprocessors, the npm packages, the protocol baselines |
| `offline.march` | `permit` in `forge/lib/net_gate.ml` | `ForgeOffline`: the message that refuses a download when forge is offline |
| `cmd_build.march` | `build` in `forge/lib/cmd_build.ml`, with `compile_flags`, the background compile and the islands | `ForgeCmdBuild`: `forge build`, all but the search for zig and the topology check |
| `cmd_test.march` | `forge/lib/cmd_test.ml` | `ForgeCmdTest`: `forge test`: which files, the staged selection, the compiled run and the interpreted one, reflection parity, lemma tests |
| `cmd_interactive.march` | `forge/lib/cmd_interactive.ml` | `ForgeCmdInteractive`: `forge interactive` |
| `cmd_bench.march` | `forge/lib/cmd_bench.ml` | `ForgeCmdBench`: `forge bench`: compile each program in bench/ for release, run it, report the times |
| `run.march` | (`Sys.command`) | `ForgeRun`: run git or rm with forge's own stdout and stderr (`Process.run_inherit`) |
| `warn.march` | (the `warned` table in `project.ml`) | `ForgeWarn`: print a manifest's unknown-key warnings, each one once |
| `graph.march` | (the `Hashtbl` in `cmd_tree.ml`) | `ForgeGraph`: a dependency graph as data, and the pure lookup function over it |
| `cmd_tree.march` | `forge/lib/cmd_tree.ml` | `ForgeCmdTree`: `forge tree` and `forge why` |
| `capgraph.march` | nothing | `ForgeCapgraph`: which dependencies hold a capability, as Datalog rules over the dependency edges, each package's needs and the capability lattice |
| `audit.march` | `forge/lib/cmd_audit.ml`: `collect`, the baseline file, `diff_grants`, the reports, `record`, `check_proj`, `run` | `ForgeAudit`: `forge audit`, `--record`, `--inferred`, `--allow-unanalyzable`; asks the compiler for each dependency's declared `needs` and for how two grants compare |
| `narrow.march` | nothing (the report has no OCaml version) | `ForgeNarrow`: `forge audit --narrow`: runs `march caps --reach` (what each dependency's reached code needs, from the grant check's own walk) and compares it with each grant; with `--apply`, writes the result and checks it. `forge/test/test_audit_narrow.ml` holds it to a plain reference and to the real grant check |
| `paths.march` | nothing (the report has no OCaml version) | `ForgePaths`: `forge audit --paths`: Datalog rules over `forge facts` that compare the calls into dependencies with the ones recorded in forge.caps.lock, whose `[calls]` section it writes. `forge/test/test_audit_paths.ml` holds it to a plain graph search |
| `impact.march` | nothing (the report has no OCaml version) | `ForgeImpact`: `forge impact`: Datalog rules over the project's facts with two versions of a dependency (`march facts --api --diagnostics`, collected by `cmd_impact.march`). `forge/test/test_impact.ml` holds it to a plain reference and to the compiler |
| `cmd_impact.march` | nothing (`forge/lib/cmd_impact.ml` only calls it) | `ForgeCmdImpact`: gets the other version of the dependency (a directory, a clone, a release from the registry) and typechecks the project with each. `swap` in the project's world puts the other version on the library path |
| `topology.march` | the reading half of `forge/lib/topology.ml` | `ForgeTopology`: topology.toml and the overlay of an environment as data, or what is wrong with them |
| `topology_check.march` | the checks, the digest and the export in `forge/lib/topology.ml` | `ForgeTopologyCheck`: a topology against what the sources declare (`march topology-index`), the bytes of `.forge/topology.json`, and which pools talk |
| `topology_gen.march` | `Topology.Gen` in `forge/lib/topology.ml` | `ForgeTopologyGen`: systemd units, ufw rules, DigitalOcean firewalls and a compose file |
| `cmd_topology.march` | `forge topology check`, `export` and `gen` in `forge/bin/main.ml` | `ForgeCmdTopology`: those commands, the compiler's derived capabilities, and plugins |
| `topology_run.march` | `plan_here` in `forge/lib/topology_run.ml` | `ForgeTopologyRun`: what `forge run` on a topology app builds, and which processes it starts |
| `json_text.march` | `Yojson.Safe.pretty_to_string` | `ForgeJsonText`: JSON over several lines, byte for byte as OCaml forge lays it out |
| `outdated.march` | nothing (the report has no OCaml version) | `ForgeOutdated`: the report of `forge outdated`: Datalog rules over the releases the registry has and the installed manifests: whose requirement holds a dependency back, and what `forge deps` would change. `forge/test/test_outdated.ml` holds it to `forge deps` |
| `edit.march` | nothing | `ForgeEdit`: a replacement at a source position, and a dependency's `grant` set in the text of forge.toml, with every other byte kept |
| `cmd_audit.march` | nothing (the query has no OCaml version) | `ForgeCmdAudit`: `forge audit --why`: reads the facts file forge writes, prints the answer |
| `facts.march` | nothing | `ForgeFacts`: reads the fact lines `march facts` and `forge facts` print (schema, relations, escapes) into Datalog facts |
| `cmd_facts.march` | nothing (the queries have no OCaml version) | `ForgeCmdFacts`: `forge facts --rules` and `forge facts --why-cap`: rules over a program's facts |
| `actors.march` | nothing | `ForgeActors`: `forge facts --actors`: cycles of calls between actors, messages nobody makes, actors nobody starts, as Datalog rules over the actor facts |
| `affected.march` | nothing | `ForgeAffected`: which tests a change reaches, as Datalog rules over the test program's graph and the record of the last run |
| `cmd_affected.march` | nothing | `ForgeCmdAffected`: the two steps of `forge test --affected` around the run: choose the tests, then write the new record. `cmd_test.march` builds and runs |
| `cmd_fix.march` | `forge/lib/cmd_fix.ml` | `ForgeCmdFix`: `forge fix`, in a project or on paths: ask `march --check-json` and apply the edits it gives |
| `cmd_query.march` | `forge/lib/cmd_query.ml` | `ForgeCmdQuery`: `forge query`: `march query` with the build's entry, library path and flags |
| `cmd_licenses.march` | `forge/lib/cmd_licenses.ml` | `ForgeCmdLicenses`: `forge licenses` |
| `cmd_clean.march` | `forge/lib/cmd_clean.ml` | `ForgeCmdClean`: `forge clean` |
| `cmd_version.march` | `forge/lib/cmd_version.ml`, `rewrite_version_line` in `versioning.ml` | `ForgeCmdVersion`: `forge version` |
| `cmd_init.march` | `forge/lib/cmd_init.ml` | `ForgeCmdInit`: `forge init` |
| `cmd_format.march` | `forge/lib/cmd_format.ml` | `ForgeCmdFormat`: `forge format`. The formatter and the parser under it are `selfhost/format.march` and `selfhost/parse.march` |
| `lint.march` | `forge/lib/cmd_lint.ml` | `ForgeCmdLint`: `forge lint`: the configuration, the files, the report |
| `lint_rules.march` | `lib/lint/lint.ml` | `ForgeLintRules`: the rules, over the tree `selfhost/parse.march` gives |
| `scaffold.march` | `forge/lib/scaffold.ml` | `ForgeScaffold`: `forge new`: the files of a new project |
| `forge.march` | the moved commands in `forge/bin/main.ml` | `ForgeMain`: the program |

Module and type names carry a prefix (`Forge...`, `Ft...`, `Fp...`, `Fl...`, `Fv...`, `Fx...`, `Fc...`, `Fk...`, `Fu...`) because
March has one global namespace for modules and one for types, and these files
are loaded next to the stdlib.

`ForgeToml` is not the stdlib `Toml` module. forge reads `forge.toml` with its
own small reader, which takes a bare `1.2.0` as a string and rejects some
things full TOML allows. A manifest must mean the same to both forges, so the
port keeps every rule and every error message.

## The program, and how forge uses it

`dune build` compiles `forge/march/forge.march` to `forge-march`, next to the
forge executable (the rule is in `forge/bin/dune`). By hand:

```bash
MARCH_LIB_PATH=forge/march:selfhost march --compile -o forge-march forge/march/forge.march

forge-march tree [--cycles]
forge-march why [--explain] [--] PACKAGE
forge-march audit [--record] [--inferred] [--allow-unanalyzable]
forge-march audit-narrow [--apply]
forge-march audit-paths [--record | --gate] [--only PACKAGE]... FACTS_FILE
forge-march --check-deps audit-paths --project
forge-march --check-deps facts [--obligations | --actors | [--explain] --rules FILE -- GOAL]
forge-march --check-deps facts [--explain] [--all] [--from FN] --why-cap CAPABILITY
forge-march ffi-add-rust --dir DIR --march-path PATH -- NAME
forge-march (cap-query | cap-coverage) [--dir DIR]
forge-march lint [--strict] [--all] --error-file FILE
forge-march search SEARCH-OPTIONS
forge-march refactor [--dry-run] rename | move | replace | fix | bundle ...
forge-march refine [OPTIONS] [-- FUNCTION]
forge-march --check-deps run-compiled [--dump-phases] [--target T] [--file FILE] -- ARGS...
forge-march --check-deps watch [--interval MS] [--clear] [--target T] -- ACTION
forge-march --check-deps release-tag --bump KIND
forge-march task TOOL.TASK -- ARGS...
forge-march doc -- ARGS...
forge-march notebook-render RENDERER [--output FILE] -- FILE
forge-march notebook-serve --port PORT [--no-open] [-- FILE]
forge-march audit-why [--explain] FACTS_FILE
forge-march --check-deps impact [--all] [--to VERSION] [--path DIR] -- PACKAGE
forge-march outdated FACTS_FILE
forge-march deps-clashes
forge-march facts-query [--explain] FACTS_FILE RULES_FILE GOAL
forge-march facts-why [--explain] [--all] [--from FN] FACTS_FILE CAPABILITY
forge-march licenses [--json] [--strict]
forge-march [--check-deps] check
forge-march --client PATH outdated
forge-march deps --printed-file FILE --error-file FILE
forge-march deps (--gate | --accept-caps)
forge-march add [OPTIONS] --name NAME
forge-march deps-update [--name PACKAGE] --printed-file FILE --error-file FILE
forge-march fix [--dry-run] [--contracts] [--only CODE]... -- [PATH]...
forge-march [--check-deps] query [--release] [--target T] [--at PASS] [--json] -- ARGS...
forge-march clean [--cas] [--all]
forge-march version [--tag] [--] [SPEC]
forge-march init
forge-march format [--check | --stdin-file FILE]
forge-march new [--lib | --tool] [--syntax-reference FILE] -- NAME
forge-march toolchain list
forge-march toolchain which
forge-march toolchain pin [--] VERSION
forge-march toolchain uninstall [--] VERSION
forge-march toolchain use [--] VERSION
forge-march toolchain install [[--] VERSION]
forge-march toolchain list --remote
forge-march upgrade
forge-march install [--force] -- NAME[@SOURCE]
forge-march uninstall -- NAME
forge-march archives
forge-march update [-- NAME]
forge-march verify [-- NAME]
```

The toolchain commands also read `MARCH_HOME`.

`selfhost/` is on the library path because `forge format` is the formatter
written there. For `forge format --stdin`, forge reads standard input into a
temporary file and names it with `--stdin-file`: a March program cannot read
all of standard input.

forge still parses the command line (options in any position, `--offline`,
`--help`, completions). For a moved command it then runs `forge-march` with
the plain form above and exits with its status
(`forge/lib/march_program.ml`). The program prints the output and its own
`error: ...` line.

forge looks for the program in this order:

1. `FORGE_MARCH_BIN`: a path, or `off` to run the OCaml code.
2. Next to the forge executable.
3. `../libexec/forge-march` from the forge executable, symlinks followed. This
   is where a release archive has it (`scripts/build-forge-march.sh`).

If it finds none, it runs the OCaml code, which prints the same.
`FORGE_MARCH_TRACE=1` makes forge say on stderr which program it runs.

forge passes two things in the environment: `FORGE_OFFLINE=1` for
`--offline`, and `FORGE_MARCH_WARNED`, the manifests whose unknown-key
warnings it has already printed, so they are not printed twice.

## The dependency check, and the registry client

`forge-march --check-deps COMMAND` compares the project's dependencies with
forge.lock before `check`, `run`, `build`, `test`, `interactive`, `bench` or
`query` (`ForgeDepsCheck.gate`). Without the option, forge has done it.
`--quiet` sends what is said about downloads to stderr (`forge bench --json`).

Everything that talks to the registry goes through one more March program, the
registry client (`forge/tasks/forge_registry.march`). It stays a separate
program because it needs OpenSSL and `forge-march` is a static binary. forge
compiles it the first time it is needed and keeps it.

Most runs never need it, and the program finds out late: after hashing every
package, or after cloning the git dependencies. So it asks for the client when
it gets there (`ForgeRegistry.client_path`):

```bash
"$FORGE_MARCH_FORGE" --registry-client FILE   # forge itself, a hidden command
```

forge compiles the client if there is none, says so as usual, and writes
`ok <path>` or the error to FILE. `FORGE_MARCH_FORGE` is the forge that started
the program; without it, a run that needs the client is an error.

`forge outdated` always needs the client, so forge gives it with `--client`.
When the toolchain cannot say what a package declares (no `march caps
--declared`), the program ends with status 3 before it prints anything; forge
then prints the table and runs `forge-march outdated FACTS_FILE` for the report.
The client runs with a limit of 30 seconds, and without `FORGE_TOKEN` in its
environment: nothing it reads needs a key.

The FFI step comes right after the check, in `ForgeFfi.prepare`: it reads the
dependencies' manifests, so they must be the right ones.

## `forge deps` and `forge add`: putting the files back

Both install first, then compare what the new packages may do with
forge.caps.lock (`ForgeGate`). `dep_change.march` does what follows:

- a package asks for more: show which calls reach the new capability, then put
  forge.lock (and forge.toml) back;
- what one asks for cannot be worked out: put the files back;
- the change is accepted (`--accept-caps`): record the calls in forge.caps.lock.

Showing and recording the calls takes the compiler's facts about the project with
the new code in place, so the files go back last.

A toolchain that has no `march caps --declared` cannot answer at all. The program
asks that first, and ends with status 3 before it changes anything; forge then runs
its OCaml code.

## `forge audit`: the compiler answers two questions

`forge audit` (with `--record`, `--inferred`, `--allow-unanalyzable`) is
`audit.march`. Two things it needs take the compiler's parser, and a March
program has none, so it asks the toolchain's `march`:

```bash
march caps --declared DIR...                              # the `needs` each directory's source declares
march caps --grant-diff [--old ENTRY]... [--new ENTRY]... # entries gained and lost, compared as scopes
```

Both only read: no stdlib is loaded and nothing is typechecked. The code
behind them is `lib/caps/declared_caps.ml`, the module OCaml forge is linked
with, so the two forges get their answers from the same functions. The output
is a magic line (`declared-caps 1`, `grant-diff 1`), then tab-separated lines
with `\t`, `\n`, `\r` and `\\` escaped.

The program runs `march caps --declared` once for all dependencies, and
`--grant-diff` only for a dependency whose recorded grant and current grant
differ as text. `--inferred` runs `march caps FILES` per dependency, as the
OCaml code does, and the two share `.forge/audit-cache` (same key, same
file).

**An old toolchain.** A project can pin a `march` from before these two
forms, and the declared mode of the OCaml audit needs no `march` at all. So
the program first runs `march caps --declared` with no directory. If that
does not print the magic line (an old compiler, a pin that is not installed,
no `march` on `PATH`), it prints nothing and exits 3, and forge runs the
OCaml audit. With `FORGE_MARCH_TRACE=1` forge says so on stderr.

`forge/test/test_audit_march.ml` holds the two equal: 160 generated projects
in declared mode (packages that depend on each other by path, `needs` in
nested modules and several files, grants in the project's and the packages'
manifests, an edit between the recorded baseline and the audit, damaged
baselines), a grant rewritten inside a recorded one, three packages granting one
dependency, a toolchain that cannot answer, and five runs in inferred mode. Each command runs twice on fresh
copies at the same path, and stdout, stderr, the exit status and
`forge.caps.lock` must be the same.

Still OCaml: the collecting half of `--why` (next section), `--laws` and
`--release`.

## A command that is only half moved: `forge audit --why`

`forge audit --why CAPABILITY` is split where the compiler's parser is. OCaml
forge reads each dependency's capability set (that parses its `.march` files,
or runs `march caps`), takes the capability lattice from the compiler's own
table, and writes both to a facts file. It then runs
`forge-march audit-why FACTS_FILE`, which reads the dependency graph itself
and answers with the rules in `capgraph.march`. The file's format is at the
top of `cmd_audit.march`. There is no OCaml version of the query, so
`forge/test/test_audit_why.ml` is its reference: it works each answer out
with a plain closure and `Cap_lattice.cap_subsumes` and compares the whole
output.

## `forge facts`: the compiler's facts, rules in March

`forge-march facts` runs `march facts` on the project's files, adds which package
each module is in, and runs the rules over the result (`project_facts.march`,
`cmd_facts.march`). `facts-query`, `facts-check`, `facts-actors` and `facts-why` do
the second part alone, for facts that are in a file already. `forge/test/test_facts.ml`
is the reference: it generates projects from a model, requires the facts to equal
the model and to sum to what `march caps` prints, and compares each `--why-cap`
answer and each project rule with a plain walk over the graph.

`forge check` runs a project's `rules.dl` after its own work, in the same program.

## What the test covers

`forge/test/test_forge_march.ml`, 35 cases:

1. 43 dependency graphs: tree, reachable set, cycles, paths, proof.
2. 509 manifests (76 written by hand, 33 `rlimit` values, 400 damaged copies
   with one character removed, added or changed): the parsed document with
   its line numbers or the error, the unknown-key warnings, then the project
   or the reason it is rejected. A project is 17 lines: every field, every
   dependency table with the source of each dependency, the grants with
   their lines, the grant each dependency ends up with, and the message for
   two declarations that disagree. Also 15 paths and 11 `FORGE_OFFLINE`
   values.
   On a cache built for the test: where 8 dependencies are found under 3
   sets of lockfile coordinates, online and offline, strict and not (96
   lookups); and the entry file of 9 projects, for a native and a JS build.
   44 sets of `forge licenses` rows (4 written by hand, 40 generated): their
   order, the table, the JSON, and whether a license is missing. The names
   and values hold quotes, backslashes, control characters and bytes outside
   ASCII, which the JSON form escapes the way OCaml's `%S` does.
   86 texts through `int_of_string_opt` (signs, the four prefixes, `_`, every
   bound near 2^62 and 2^63); 65 texts as versions, with the three bumps of
   each one that is a version and its order against all the others; 70 pairs
   of current version and bump for `forge version`; and its rewrite of the
   `version` line in 71 manifests with 3 new versions each.
   57 texts as constraints, each one that is a constraint printed and tested
   against every version; 197 lockfiles (20 written by hand, 27 written by
   the OCaml writer, 150 damaged copies): the entries, the manifest hash,
   the format, the toolchain, the coordinate of each dependency, and
   whether two manifests have drifted; the
   lockfile text for 27 sets of entries; the hash of 64 manifests; 21 tags,
   14 pin files, 56 `march` requirements and 7 drift pairs.
   The build's library path, on 26 projects on disk, for a dev and a
   release build of each: the directories, the dependencies found level by
   level, the grants text or the reason a grant is refused (for the build's
   own path and for the other build's), the shell prefix, and the grants
   file it names. The projects hold path, git and registry dependencies, a
   cache with a locked version beside another one, a cycle, a dependency
   that shadows one further away, links that loop, lead nowhere or lead to
   another library, a project reached through a link, a toolchain pin that
   is and is not installed, and each way a grant is placed or refused
   (the project's own and a dependency's: not installed, off the path, two
   declarations that disagree, a manifest that cannot be read).
   Also 13 texts through MD5, 12 file names as test files, and 9 prefixes
   read back for their grants file.
   For `forge check`: 30 texts as compiler output (rendered headers, the
   one-line form, colour sequences, near misses), their counts and the text
   without colour; 8 summary lines; 18 prefixes read back for their library
   directories; and for each project of the build fixture the cache key (as
   an app and as a library, the files in both orders), the sources under
   its library path, and the identity of the compiler its prefix runs.
3. The two programs on the same projects on disk, 54 runs (35 of `tree` and
   `why`, 19 of `licenses`): what they print, the exit status and stderr.
4. The handover: `forge` with the March program against `forge` with
   `FORGE_MARCH_BIN=off`, 70 command lines; what forge passes to the program
   and that its status comes back; and that forge finds the program dune
   built next to it.

5. `forge clean`: 12 project trees, each built afresh for every run, 4 forms
   of the command on each, from the OCaml code, from the March program alone
   and from forge handing over to it (57 comparisons of three runs). What is
   printed, the exit status, stderr, and every directory, file and link left
   on disk must be the same. The trees hold files with every near miss of a
   dependency-grants name, links (some dangling) in place of `.march`,
   `build` and `cas`, files in place of directories, a directory that cannot
   be written, a rejected manifest and no manifest.

6. `forge version`: 12 trees (no repository, a clean one, changed, staged
   and unknown files, tags that are taken, no `version` key, a pre-release, a
   version that is not semver, an indented `[project]`, a rejected manifest,
   none), 10 forms of the command on each, plus 8 more command lines. The
   same three runs as for `clean`; compared are what is printed, the status,
   stderr, the manifest afterwards, and the repository's commits, tags and
   status.
7. `forge init`: 7 directories (names with a space and a quote, a manifest
   that is there, `forge.toml` as a directory and as a dangling link, a
   directory inside another project), the same way.

8. `forge toolchain list`, `which`, `pin` and `uninstall`: 13 trees (a March
   home with installed toolchains and an active one, none at all, pins that
   are good, not installed, not a tag, empty or a directory, an active link
   that dangles, is a file, or is absolute, names that sort by byte, and
   `~/.march` in place of `MARCH_HOME`), 11 forms each and 7 more command
   lines, the same three runs.

9. `forge new`: 16 forms of the command (the three kinds, names with a
   space, a dash and odd underscores, a name that is taken, one inside a
   missing directory, one under a file), each with and without a syntax
   reference beside the stdlib. Compared through forge: what is printed, the
   status, stderr, every file and directory left (the new repository
   included) and the text of the project's files. The texts themselves
   (`forge.toml`, the source and test files, the README, `.editorconfig`,
   `.gitignore`, `.march-lint.toml`) are compared in the transcript for 11
   names and the three kinds.
10. `forge format`: 7 trees (files that need formatting, files that do not
    parse, a linked directory, a directory named like a source file),
    `format` and `format --check` on each, one from a subdirectory, a second
    `format` after the first, and 6 texts through `--stdin`: stdout, stderr,
    exit status, and every file's permissions and text afterwards.

11. `forge check`: 22 trees (libraries and apps that pass, warn and fail; an
    entry under lib/, outside it, alone, and missing; no files; test files
    only; a run from a subdirectory; a dependency with an unknown key; a
    dependency granted nothing, granted what it uses, and granted but not
    installed; a dependency for development only; a library with no file of
    its own name, and one with an `entrypoint` key; a compiler that fails
    with no error line, and one that prints an error and exits 0; a rejected
    manifest; none). In each tree forge runs `check` twice, with the OCaml
    code and with the program. In the 17 trees with no dependency, where the
    preflight has nothing to do, the program alone runs it twice too.
    Compared are what both runs print (times masked), their statuses,
    stderr, every `march` command line that was run and whether colour was
    asked for (the `march` on `PATH` records them), the temporary files
    left, every file left, and the contents of the cache entries and the
    grants file. The test requires that a passing check runs the compiler
    once for two checks and prints a stored warning again.
    Three trees run the real compiler. In the others the `march` on `PATH`
    is a stand-in that writes down its arguments, the library path and the
    grants file it was given, prints what the tree says it should, and
    exits: forge's part of a check does not depend on what the compiler is,
    and sixty real compiler runs took this case past the time the CI shard
    has.

12. A release archive's layout: `bin/forge` with `libexec/forge-march`, asked
    by `scripts/check-forge-march.sh`, which must fail without the program;
    and forge started through a symlink.

13. `forge run` and `forge compile`: 13 trees for `run` (an app; one that
    exits with 3; a run from a subdirectory; a missing entry; an entry for
    the browser too; a file outside any project; a rejected manifest; a
    program that does not typecheck; a dependency with an unknown key, one
    for development only; a grant that cannot be placed; `[[ffi]]`
    sources), with 30 forms of the command between them (the entry, a named
    file, arguments with spaces, an empty argument and a `--`,
    `--dump-phases`, a file that is not there, a directory), and 7 forms of
    `compile` (files that compile, one that does not, one that is not
    `.march`, one that is not there, a name that starts with a dash). Each
    program is given a line on stdin, prints its arguments, and writes to
    stderr. Compared, between the OCaml code, forge with the program and
    (where there is no dependency) the program alone: what is printed, the
    status, stderr, every `march` command line with the library path and
    grants file it was given, and every file left. Two trees for `run` and
    one for `compile` use the real compiler, the others a stand-in as in 10.
    The interpreter's command line is also compared in the transcript, for
    96 combinations of prefix, flags, arguments and entry. Also `--grant`,
    and a `MARCH_GRANT` in the environment, for a program that needs less
    than `forge-march` does; and a signal sent to forge while the program
    runs.

14. `forge build`: 18 trees and 26 forms of the command (an app, for a dev,
    release, JS, Linux and browser build; `run --compiled`; warnings in the
    entry and elsewhere; an entry that does not compile; a slow entry beside
    a file that does not typecheck, whose compiler must be stopped; an
    entry
    outside lib/, missing, and one for the browser; libraries; islands; hot
    reload, `pin_main`, `[[ffi]]` and generated files; what a forge that
    died left behind; dependencies with grants). Each builds twice in one
    tree, so the second replaces the first one's files. Compared as in 10,
    with the calls to `march` sorted, since two run at once. One tree uses
    the real compiler. The compiler's flags (180 combinations), the module
    an `@island` marks and the renaming of the staging directory are in the
    transcript.

15. `forge test` and `forge interactive`: 33 trees and 88 forms of the
    commands (every test file, one, several, a directory, one outside
    `test/`, one that is not there, a helper; from a subdirectory; the
    interpreter, by `--coverage` and by `MARCH_TEST_INTERPRETER`; no
    project; a workspace; a path with a space and a quote; links that lead
    nowhere and in a loop; a `test/` that is a link; an old staged selection; a test that does not
    compile, one that fails, one that is killed; parity and lemma runs that
    pass, find a mismatch, compare nothing, or fail to check; every kind of
    dependency, with grants; a preprocessor; `[[ffi]]`; a `MARCH_GRANT` in
    the environment). Compared as in 12, with the target of every link that
    is left. The test program and the REPL each read a line of stdin. One
    tree uses the real compiler.

16. `forge bench`: 15 trees and 33 forms of the command (all benchmarks,
    some, none, `--json`; one that fails, one that is killed, one that does
    not compile; names with dots, quotes and spaces; a link that leads
    nowhere; `[[ffi]]`, `pin_main`, dependencies with grants). Compared as in
    12, with the decimals of each time masked. A program that sleeps a
    second must be reported at a second or more, and a quick one run after
    it at less. The stdout of a `--json` run must parse as JSON. The report itself is in the
    transcript, for 16 times and 11 names, in both formats.
17. The hash of a package: 200 generated trees (links, one that leads nowhere
    and one back to its own directory, odd names, empty and binary files, the
    files that do not count), with and without macOS's `._NAME` files; and
    15 checksum texts.
18. The dependency check of `forge check`: 48 setups (a package changed,
    emptied or missing; an archive missing, corrupt or not one; a repository
    or commit that is gone; a forge.lock that is absent, not one, out of date,
    of the first format, or with another hash), online and offline, compared
    as in 10 with the whole package cache.
18. The same check in front of `run`, `build` (dev, release, JavaScript),
    `test`, `interactive` and `bench`: 16 setups, seven of them from 17, the
    others with packages only the tests or development use, C code, a missing
    entry and grants. Online and offline, and who does the check.
19. `forge fix`: 22 trees and 62 forms of the command, with a `march` that
    prints fixes kept beside each file (every kind of edit, edits that
    overlap or do not fit, guesses, lines that are not a fix, links, files of
    other projects, fixes that uncover others), compared with every file and
    the calls to `march`.
20. `forge query`: 14 trees and 46 forms of the command (hot reload, a
    topology, protocols, C code, dependencies, no project).
21. `forge outdated`: projects whose packages are current, behind, retired,
    unknown to the registry or under another checksum, with and without a
    baseline and with a `march` too old to answer; packages held back by others.
    The report has no OCaml version, so the OCaml side prints the table and
    has the program write the rest from its facts. A shell script stands in for
    the registry client, so the requests, their number and the client's
    environment are compared too.
22. The version solver: 4,000 package graphs made at random from a fixed seed,
    each with the versions chosen or the whole text of the explanation.
23. `forge deps`: some 50 trees and 114 forms of the command, with real git
    repositories and the registry client of 21 (dependencies of dependencies,
    patches, damaged and missing copies, the cache layout before versions,
    archives that do not match, a refused capability, `forge add`), compared
    with forge.lock, the whole package cache and the requests.
24. `forge add`, and the gate: 22 projects and 64 forms of the command (every
    kind of source, every section, odd layouts of forge.toml, a baseline that is
    missing, damaged, declared or inferred, grants, upgrades that ask for more),
    compared as in 23.
25. `forge toolchain install`, `use`, `list --remote` and `forge upgrade`: 24
    setups and 52 forms of the command. A `curl` in shell serves the releases from
    the disk and a `uname` says which platform it is, so every platform, a
    release with no checksum, a wrong one and an odd archive are covered. The
    token in `GITHUB_TOKEN` must not show up anywhere.
26. `forge install`, `uninstall`, `archives`, `update` and `verify`: 14 setups and
    61 forms of the command, with git repositories on the disk.
27. C code and Rust crates: 21 projects with every kind of section, for every
    target, in front of `run`, `build`, `test`, `interactive`, `bench` and `query`.
    A `cargo` in shell writes the archives, or fails.
28. What comes before a compile: 34 projects and 65 commands, in front of `build`,
    `run`, `test` and `query`: lockfiles that are fresh, old or from another
    toolchain; a toolchain that does not suit the project, or has to be
    installed (from a `curl` in shell); preprocessors, with files changed within
    one second; npm packages; protocol baselines; a topology.
29. `forge TOOL.TASK`, `forge doc` and `forge notebook`: 33 setups and 78 forms of
    the command: where a task is found, its library path through the dependencies
    of dependencies, which stdlib and compiler it gets, notebooks in and outside
    a project, and a browser that is opened.
30. `forge run --compiled`, `forge release tag` and `forge watch`: 17 setups and 40
    forms of the first two; and 5 sessions of `forge watch`, each with changes to
    the sources one after another and a Ctrl-C at the end.
31. Ctrl-C while the program that `forge watch` started is running.
32. `forge lint`: 12 projects and 20 forms, with the real compiler and with one
    that has no `march lint-types`: every severity, a config for every rule, configs
    that are wrong, files that do not parse.
33. `forge search` and `forge refactor`, the same way: 4 projects with path, git
    and registry dependencies, whose files change between two searches; 5 projects
    and 24 forms of `refactor`, comparing every file.

34. `forge refine`: 25 projects and 51 forms. The answers of the compiler are files
    in the project, so no solver is needed; the real compiler makes the edits.

35. `forge facts`: 12 projects, comparing the text of all facts, with the real
    compiler and with two that have no `march facts`; and `forge check` with a
    rules.dl that holds, that does not, and that cannot be read. What the rules
    make of the facts is `forge/test/test_facts.ml`'s.

The cases take about 15 minutes one after another. The dune rules split them into
four parts (`MARCH_TEST_SHARD=K/4`) and run `forge-march` as dune built it;
`dune build @forge/test/runtest-forge_march` runs just these.

A `forge run` that Ctrl-C ends can report another code than the OCaml forge:
130 where OCaml's `Sys.command` gives 255.

forge finds the syntax reference (a file beside the stdlib of forge's own
install) and gives its path to the program, so `forge new` is compared only
through forge, not from the bare program.

forge's front end loads the project around the current directory before any
command runs, and prints its unknown-key warnings. `forge init` reads no
project, so for a directory inside another project the bare program prints
no warning; that one tree is compared through forge only.

Not covered: a run with `HOME` unset (OCaml forge stops at startup without
it), and a name or license with a NUL byte in it (the test writes its rows as
March string literals, which cannot hold one). When the test runs as root,
nothing is unremovable, so rm's message for a tree it cannot remove is
compared only for other users. A major, minor or patch number at OCaml's
largest int, where a bump overflows. A machine with no `git` or `rm` on
`PATH`: OCaml forge shows the shell's "not found", the March program shows
nothing; both then report the same failure.

## A command that is half moved: `forge check`

`forge check` does three things. First the dependency preflight
(`Cmd_build.deps_preflight`): it hashes every cached dependency against
forge.lock and, online, fetches again one that does not match. Then the
check itself: work out the library path and the grants, run one
`march check` over the project's files, keep a passing result in
`.forge/check-cache`, and print the summary. Last, for a project with a
`rules.dl`, the project's own rules.

The preflight stays in OCaml (it needs the registry and git clients). forge
runs it, then runs `forge-march check` for the rest. The program loads the
project again; the preflight changes nothing the program reads, except a
dependency tree it had to replace. With `FORGE_MARCH_BIN=off`, or with no
program, the OCaml code does the first two parts.

The rules run after the program has passed the check
(`Cmd_check.project_rules`, from `forge/bin/main.ml`). Collecting the facts
they read is still OCaml (`cmd_facts.ml`); the rules themselves are
`forge-march facts-check`. `forge-march check` on its own does not run them.

The two write the same cache: the key is the same MD5 over the same bytes
(the compiler has an `md5` builtin), so a check passed by one is a hit for
the other.

## A second half-moved command: `forge run`

`forge run` with no `--compiled` runs the entry, or one named file, through
the interpreter. forge's OCaml code keeps what comes first: it decides what
kind of run this is (a topology app has a command of its own, below), sets `MARCH_GRANT` for `--grant`, and for a run inside
a project installs the toolchain when it is missing
(`Cmd_run.prepare_interpreted`). It then runs
`forge-march --check-deps run [--dump-phases] [--file FILE] -- ARGS...`,
and the program finds the entry, checks the dependencies, works out the FFI
flags, the library path and the grants, and runs the interpreter with its own stdin, stdout and stderr
(`Process.run_inherit`).

`forge compile FILE` is moved whole: it reads no project.

## `forge build`

`Cmd_build.build` looks for zig (for a Linux target). It then runs

    forge-march --check-deps build [--release] [--hot-reload] [--dump-phases] [--frozen]
                      [--target T] [--suffix S] [--topology-env NAME] [--topology-pools POOLS]
                      [--protocol-flags FLAGS] [--after-flags FLAGS] --started MS --error-file FILE

A deploy passes the environment and the pools of the build, its own protocol
baselines (`--protocol-flags`) and flags to go last (`--after-flags`).
The program checks topology.toml (`ForgeCmdTopology.gate`), the lockfile and the toolchain, runs the preprocessors,
checks the dependencies, does the FFI step, installs the npm packages (for
JavaScript), works out the library path and the output's name, compiles the entry into a staging
directory while it checks every other file, prints the summary, and builds
the islands.

Eight places call `Cmd_build.build` (`forge build`, `forge run --compiled`,
`forge watch`, release and deploy) and use its result as a value. So the
program prints no closing line, and it writes its error into the file it is
given; `March_program.run_result` turns that back into a `result`.

One difference: when a built file cannot be moved into place, the March
code's message does not say why.

## `forge watch`, `forge release tag` and `forge run --compiled`

They build, test and run in one process, so nothing starts forge again. `forge
watch run` on an app with a topology.toml still uses the OCaml code, as `forge
run` does.

`File.mtime` counts whole seconds. For a file written less than three seconds
ago the watch also keeps its hash, so two edits within one second are two changes.

## `forge test` and `forge interactive`

forge runs

    forge-march test [--verbose] [--coverage] [--skip-properties] [--release]
                     [--reflection-parity] [--affected [--explain]]
                     [--filter P] [--seed S]
                     [--file FILE]... --error-file FILE
    forge-march interactive --error-file FILE

`forge watch` and a workspace run go on after a failed test run, so the
error comes back as for `forge build`.

`forge test --affected` has no OCaml version: without the program, forge says
so and runs every test. forge refuses the options that do not go with it
before it prepares anything. `forge/test/test_affected.ml` tests it.

`forge test --upgrade-from` is not moved.

`forge bench` is split the same way:
`forge-march bench [--json] [--filter NAME] --error-file FILE`.
It times a program with `System.monotonic_ns`; OCaml reads the wall clock.

## `forge lint`: the compiler answers one question

The rules run on the tree of the parser written in March. Two of them need
types: `safety/discard-result` and `dead-code/unreachable-after-diverge`. For
these the program writes the files' names into a file and runs
`march lint-types LIST`, which prints the span of every expression of type
`Result` or `Never`. With both rules off it does not run the compiler.

As with `forge audit`, a pinned toolchain may not have the command. The
program then exits with status 3 before it prints anything, and forge runs
the OCaml code; `FORGE_MARCH_TRACE=1` says so.

`forge/test/test_lint_march.ml` holds the two equal. A change to a rule is a
change to `lib/lint/lint.ml` and to `lint_rules.march`.

## Commands the compiler answers whole

`forge search` and `forge refactor` need the parser and code shared with the
compiler, so the compiler runs them: `march search` and `march refactor`. The first writes to the terminal
itself, so the program asks `march search --probe` before. `forge refine --apply`
asks `march refine-edit --probe` before it prints or changes anything.

`forge cap query` and `forge cap coverage` read `march cap-scan FILE...` (or
`--under DIR`, for every source file in it, the tests too): `march-cap-scan 1`,
then `file PATH` and a line for each declaration, function and test, or `error
PATH MESSAGE`. The fields are escaped as in `march facts`.

`forge topology check`, `export` and `gen` read `march topology-index ROOT`:
`march-topology-index 1`, then a line for each function, actor, protocol and
message, and for each function what it calls and which protocol roles it starts.
The compiler resolves the names in the calls, so the rules for that stay in one
place (`Topology.index_text`). `export` and `gen` also ask `march --topology
DIGEST --topology-derived FILE` for the capabilities each pool's code needs. A
plugin's exit status is the command's, so the program cannot use status 3 for "this
compiler cannot say". It writes into the file `--old-file` names instead.

A build and `forge run FILE` check the topology first, too. An older toolchain
has no `march topology-index`. forge finds that out with `march topology-index
--probe`, does the check itself, and puts `--topology-checked` in front of the
command. It does this only for a project with a topology.toml.

`forge run` on a topology app asks for a plan:

```
forge-march --check-deps topology-plan [--processes] [--env NAME] [--dump-phases] [--after-flags FLAGS] --plan-file FILE --error-file FILE
```

The program loads the topology, builds one program for every pool (or, with `--processes`, one for the pools that share
one and one for each isolated pool), and writes to FILE as JSON where each program is and which processes to start.
forge reads that, picks the ports, and starts, watches and stops the processes (`Topology_run`, `Procs`). That part stays
in OCaml: March cannot start a process in a session of its own or signal a group. forge also works out the flags of
`--hot-reload` (`--after-flags`), which can take the parser. `forge test --upgrade-from` starts the old version the same way.

`forge release build` is

```
forge-march --check-deps release-build --profile P [--target T] [--tar] --launcher FILE --result-file FILE --error-file FILE
```

The launcher is a shell script of 400 lines that both versions write. It is kept once, in
`forge/lib/release_launcher.ml`: forge writes its text to the `--launcher` file, with `@APP@` where the app's name goes.
The program writes the paths of what it made to the result file, and forge prints them.

`forge cap inspect` and `forge cap run` are

```
forge-march cap-inspect [--json] [--deny CAP]... [--allow-only] [--allow CAP]... [--allow-foreign] [--strict] -- BINARY
forge-march cap-run [--allow-only] [--allow CAP]... -- BINARY ARGS...
```

Both ask `march cap-binary BINARY` (`Cmd_cap.binary_text`), which prints `march-cap-binary 1` and then what the binary
holds: capabilities and the symbols that show them, who uses and declares them, the directories it declares (resolved on
this machine), the text for `--json`, and the capability lattice. The last line is `end`. Without it the answer was cut
short, and the program refuses it: a missing line would make the binary look as if it can do less. The program asks the
`march` beside forge first, which has the tables forge has, and only then the one of the directory. These two commands are
security checks, so `cap_sandbox.march` and `cap_sandbox.ml` are compared over every set of the capabilities with a rule.

`forge phases` is `forge-march phases --port PORT --page FILE`. FILE is the viewer's page (`tools/phase-viewer.html`, which
is built into forge); the program removes it once it is read, because Ctrl-C ends both programs. `Socket.listen` takes
connections from the network unless `HttpServer.bind_host` was called before, so the program calls it.

`forge deploy --plan`, for an environment reached by ssh, ends in `forge-march deploy-plan FILE`. forge builds the patches
and asks the nodes what they run, which needs the deploy key and an ssh tunnel. It writes the answers, and where the files
are, to FILE (`Deploy_plan.ask_json`). The program reads the files, with what forge kept of the last deploy
(`.forge/deploy/<env>/`), and prints the plan. When it cannot read one it prints nothing and exits with 3, and the OCaml
code answers. A deploy itself still follows the OCaml plan: here March only says what would happen.

`forge observe REQUEST`, `forge top`, `forge status` and `forge diagnose` are whole in March (`--socket`, `--env`, and the
rest of the options as forge has them). forge turns a debug flag (`--state`, `--crashes-full`, `--trace-*`) into `--debug`, a
count, and that many words (`Cmd_observe.debug_words`); the program reads the key and signs the request. forge keeps the
interactive view, `--panel` and the crash dumps. In a project with a
`topology.toml`, `forge-march status` prints nothing and exits with 3, and forge answers. `forge-march diagnose` is the
exception to what 3 means: it is the command's own status for a node that could not be asked.

`forge host init` is `forge-march host-init`. A script holds the cluster's secret or a node's key, so it goes to `sh -s` on
ssh's standard input, from a file in a directory that only the user can read. The comparison test never runs a script: it
wants the same bytes as the OCaml code's, and `test_host_init.ml` runs those. A `.forge/hosts/<env>.json` that is not as forge
writes it gives an error in other words than the OCaml command's.

A reply that is not JSON gives `observe: malformed reply: ` and then the parser's words, which are not Yojson's. That is the
one difference from the OCaml commands. `forge/test/test_observe_march.ml` holds the rest equal, against a stand-in node.

Nodes hash `.forge/topology.json`, so its bytes must not change. `json_text.march`
follows OCaml's `Format`: a margin of 78, counted in characters.

## What forge does around the program

`March_program.spawn` starts the program directly, with no shell between.

- **`MARCH_GRANT`** narrows the authority of a March program, and
  `forge-march` is one. forge takes it out of the program's environment and
  passes it as `FORGE_MARCH_GRANT`; `forge run`, `forge test`,
  `forge interactive` and `forge bench` put it back for the program the person runs.
- **Ctrl-C** reaches forge, the program and what it runs. forge and the
  program both wait for the child to stop (`Process.run_inherit` ignores
  SIGINT and SIGQUIT meanwhile), so a server that drains is not left behind.
  When Ctrl-C ends the program itself, forge ends the same way, so
  `forge watch` does not start another build.

What differs from the OCaml code in `forge check`, none of it visible in the test:

- **Is stderr a terminal?** OCaml asks `Unix.isatty`. March has no such
  call, so the program runs `test -t 2` in a child that shares its stderr.
  The answer decides whether the compiler is asked for colour and whether a
  cached result is printed in colour. The test's stderr is a file, so only
  the plain branch is compared.
- **The time in the summary line** is read in whole milliseconds and rounded
  to hundredths; OCaml formats a float. The two can differ in the last digit
  for a time that falls on a half.
- **A directory walk** stops at a directory already on its own path. OCaml
  knows a directory by device and inode; the March code compares real paths
  (`File.real_path`). They agree unless one directory has two names that
  are not links.
- **Temporary files** (the grants file, a cache entry, the compiler's
  stderr) are named with the process id; OCaml uses a random name for two
  of them.

`build_paths.march` and `check.march` print no warnings themselves. A
function that reads a dependency's manifest returns its path and warnings,
and the command prints them with `ForgeWarn.fresh`.

## What comes next

Shipping through opam. The release archives carry `forge-march`, but
`opam install forge` installs only `forge`, so a forge from opam still runs
the OCaml code for `forge tree` and
`forge why PKG`, `forge licenses`, `forge clean`, `forge version`,
`forge init`, `forge new`, `forge check`, `forge run`, `forge compile`, `forge build`, `forge test`, `forge interactive`, `forge bench`, `forge audit`, `forge fix`, `forge query`, `forge outdated`, `forge deps`, `forge add`, `forge upgrade`, the archive commands and the `forge toolchain` commands, and has no `tree --cycles` or `why --explain`: those two are
Datalog queries, the only Datalog engine is `stdlib/datalog.march`, and
without `forge-march` forge says that the program is missing. Once every way
of shipping forge ships `forge-march` too, `deptree.ml` and `cmd_tree.ml` can
go. See `specs/todos/2026-12-24-forge-depgraph-in-march.md`.
