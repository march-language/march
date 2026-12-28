# Dev builds leave hot reload out

Decision 4 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`, settled by the owner on
2026-12-28: hot reload affects deploys, not dev compilation.

Before, any project with a complete `[hot-reload]` section passed `--hot-reload` on every
`forge build`. That turns off the pre-mono prune, early DCE, `Hof_spec` and other passes, so a dev
build of such a project carried far more code through the TIR passes.

- `Cmd_build.build ?hot_reload` defaults to `release`. The March half takes `--hot-reload` on
  `forge-march build` (`FbOptions.hot_reload`).
- `forge release build` always passes `~hot_reload:true`, also for `--profile debug`: a bundle is
  what `forge deploy hot` patches.
- Topology deploys and `forge run --processes --hot-reload` are unchanged. They hand their own
  flags over (`Topology_run.hot_reload_flags`).
- `forge build --hot-reload` is the explicit form for a debug server.
- `forge query` describes the build `forge build` runs, so it follows the same rule.

Test: `forge/test/test_release_build.ml`, "only deployable builds are hot-reload builds".
