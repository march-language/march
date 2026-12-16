# Compiled: an app actor named like a library module's actor

Logged 2026-11-23 by ocap phase 6, Task 5 fix round 1, as the second half of
`2026-11-23-interface-eager-default-sigbus.md` (the first half, the eager interface default,
is fixed: `specs/progress/2026-12-16-interface-eager-default-sigbus.md`). It does not involve
grants: it fails with no grants file. One `test/test_dep_grants.ml` `frames` case runs interp
only because of it.

**An app actor sharing its name with a library module's actor** fails to compile.
`test/dep_grants/apps/actor_name_clash` with `deps/lifecycle`, where both define `actor W`,
fails with clang `invalid redefinition of function '$actordrop$W_Actor'`.

When it is fixed, add native mode to the `frames` case
"an app actor named like a dep actor keeps the app's authority".

## Findings 2026-12-16

The drop glue is only where clang notices. `--dump-tir` of the fixture shows the whole actor
is keyed by its bare name: two `record W_Actor` and two `type W_Msg` definitions, but ONE
`W_spawn`, `W_dispatch`, `W_on_stop` and `W_inspect` (the library's), and both `spawn(W)` and
`spawn(Lifecycle.W)` call that one `W_spawn()`. `Drop.run` then makes one `$actordrop$W_Actor`
per record definition, which is the redefinition. Qualifying the drop-glue name alone would
turn a compile error into a silent wrong actor.

This is the cross-file case of `specs/progress/2026-09-28-nested-actors-same-name-collide.md`.
`Desugar_actor_names` (`lib/desugar/desugar_actor_names.ml`) renames same-named actors inside
ONE file's module tree, and every actor of a STANDARD-LIBRARY file (`Topology__Anchor`), so an
app actor can share a name with a stdlib one. A library found on `MARCH_LIB_PATH` is neither:
its root-level actor keeps the bare name, and so does the app's.

The fix needs a decision, which is why it was not done in the 2026-12-16 release pass:

- Rename every actor of a library file, as for the stdlib. Simple and per-file, but it
  changes the spelling of every library actor's glue (`X_spawn`, `X_dispatch`), which the
  hot-reload manifest and `forge deploy` compare across builds.
- Rename only on a collision. Keeps today's spellings, but the collision is known only once
  every file is loaded, and desugar runs one file at a time (the resolver would have to pass
  the set of taken actor names in, and the per-file desugar cache key would have to carry it).

Until then the interpreter is right and a compiled build stops at clang.
