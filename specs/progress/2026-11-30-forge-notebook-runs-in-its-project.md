# forge notebook serve runs a notebook in its project

**Logged:** 2026-11-30 · **Status:** done

## Problem

`forge notebook serve FILE` (forge/lib/cmd_notebook.ml) looked for a `forge.toml`
only in the notebook's own directory and created one there when absent. A notebook
kept in a project's `examples/` or `notebooks/` folder therefore got an empty
manifest beside it and saw none of the project's code. The lib paths it built
covered path and git dependencies only (registry deps returned nothing), never the
project's own `lib/`, and were set as `MARCH_LIB_PATH` on the Scroll server's own
compile, where the project's dependency grants fail with `dep_grant_invalid`
(the grants name libraries that compile never loads). The toolchain came from the
caller's cwd, and cells ran in whatever directory the server was started from.

## Change

- `find_project_root` walks up from the notebook's directory to the nearest
  `forge.toml`; a notebook-local one is created only when there is none.
- `notebook_env_of_project` takes the lib paths from `Cmd_build.lib_paths`
  (project `lib/`, transitive path/git/registry deps, `.forge/generated`,
  `config/`) and the grants file from `Cmd_build.dep_grants_env`.
- Those reach the cells' REPL through `FORGE_NB_LIB_PATH` and `FORGE_NB_DEP_GRANTS`
  (Scroll exports them as `MARCH_LIB_PATH`/`MARCH_DEP_GRANTS` when it spawns the
  REPL); Scroll's own compile sees only its own lib paths.
- `march` and `MARCH_STDLIB` come from `Toolchain` resolved at the project root, so a
  `.march-version` pin applies; the server runs with the project root as cwd
  (`FORGE_NB_ROOT` names it).

Tests: `forge/test/test_notebook.ml` (enclosing project found, none above a loose
directory, project `lib/` and a path dependency on the cells' path).

Verified end to end with march_ml's `examples/scroll/electricity_replay.scrollmd`
launched from an unrelated directory: the notebook found `march_ml`, read its replay
report by a project-relative path, and ran on the pinned v0.8.0 toolchain.

The Scroll side (0.8.0 port without bastion, tables, charts, controls, stale-cell
reruns) is on the scroll repo's `notebook-experience` branch.
