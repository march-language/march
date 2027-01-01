# The dependency typecheck layer

A project's dependencies do not change between edits of its own modules. The compiler
typechecks them once, stores the state that check ends in (a *layer*), and on the next build
loads the layer and typechecks only the project's modules.

Package A3 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`. Measurements and the
decisions behind this design: `specs/progress/2026-12-26-typecheck-dependency-layer.md`.

## Where the code is

| Part | File |
|---|---|
| What a layer holds, its key (check half), eligibility, the staged check | `lib/typecheck/typecheck.ml` (`layer_capture`, `layer_install`, `layer_key`, `layer_ineligible`, `check_module_core ?layer`) |
| The hooks type, `decl_file`, table helpers | `lib/typecheck/typecheck_layer.ml` |
| The key's view of the nominal-identity tables | `lib/typecheck/typecheck_nominal.ml` (`layer_key_view`) |
| The key (driver half), the builder process, the switch, verify mode | `bin/stage_typecheck.ml` |
| The store | `lib/cas/tc_layer_store.ml` |
| The lazy stdlib seed | `bin/main.ml` (`get_stdlib_tc_seed`) |
| Tests | `test/test_typecheck_layer.ml` (suite `compiler`, group `typecheck-layer`) |

## What changes for a user

Nothing in what the compiler accepts, rejects or prints. A build of a project that has
dependencies is faster after its first two builds. Three switches:

| Variable | Effect |
|---|---|
| `MARCH_TYPECHECK_LAYERS=0` (or `off`) | No layers: every typecheck is whole-program. |
| `MARCH_TYPECHECK_LAYERS=eager` | Build the layer on the first build that needs it, not the second. |
| `MARCH_TYPECHECK_LAYERS=verify` | Also run the whole-program typecheck, in a second process, and exit 3 if the two differ in any diagnostic, in the type of any expression, in any top-level scheme or in any function's own capabilities. |
| `MARCH_TYPECHECK_LAYERS_DEBUG=1` | One `[tclayer]` line on stderr per typecheck: `hit <key>`, `built <key>`, or `off: <why>`. |
| `MARCH_TYPECHECK_LAYER_MAX_MB=N` | Size limit of the store (default 1024). |

`forge clean --cas` removes the store. To check a project against the whole-program typecheck:
`MARCH_TYPECHECK_LAYERS=verify forge build` after a source edit (forge skips a check it has
cached).

## Which modules are "dependencies"

The compiler sees one entry file and `MARCH_LIB_PATH`. It takes the project's directory to be
the nearest directory at or above the entry file that holds a `forge.toml`, else the entry
file's own directory. A directory on `MARCH_LIB_PATH` outside the project's directory (and not
around it) is a *dependency root*, and a top-level public module whose file is under one is a
dependency module (`Stage_typecheck.dependency_roots`).

A program with no dependency root gets no layer and is checked exactly as before. That is every
single-file program and every project whose library path stays inside its own directory.

## What a build does

`check_module_core` runs these steps. Steps 1 and 5 are unchanged from a whole-program check.

1. Reset the per-check tables and compute the nominal identities over the whole program.
2. Split the top-level declarations into the dependency modules `L` and the rest `R`. Compute
   the whole program's module order (`reorder_decls`) and keep it on each side: `L` is checked in
   the order the whole-program check would check its members in, and so is `R`.
3. If the split is not allowed (below), go on as a whole-program check.
4. Ask the store for the layer of this key.
   - **Found:** install it (`layer_install`). The check now holds the state "pass 1 and pass 2
     have run over `L`".
   - **Not found:** fork. The child runs pass 1 and pass 2 over `L` on the stdlib seed, and
     writes the state (`layer_capture`) to the store. The parent waits, then reads the file and
     installs it, exactly as a later build does.
   - **Refused** (the child found a type error in a dependency, or printed something): go on as
     a whole-program check. The refusal is stored under the key, so later builds do not try again.
   Then run pass 1 over `R`, and pass 2 over `R`.
5. Run the end-of-check sweeps over the whole program (capability closure, grants, exhaustiveness
   reports, capture analysis and the rest).

**The builder is a child process on purpose.** The parent never runs the dependency check
itself. So a build that made the layer and a build that found it run the same code on the same
bytes: there is no "cold path" that could behave differently from the "warm path". A table the
layer forgets to carry is missing in both, and shows up as a difference from the whole-program
check, which `=verify` reports on any run.

**The second build makes the layer, not the first.** A build that finds no layer records the
key and does a whole-program check; the next build with the same key builds the layer
(`Stage_typecheck`, the `.slot` file). A project whose dependency sources change on every build
(a path dependency under active development) therefore never pays for a layer it cannot reuse.
`MARCH_TYPECHECK_LAYERS=eager` and `=verify` build on the first miss.

**The stdlib seed is not loaded on a hit.** A whole-program check starts from the cached stdlib
environment (23 MB). The layer holds the environment after the dependencies, which includes the
stdlib's, so a hit needs only a small summary of the seed (`Typecheck.seed_summary`, stored
beside the stdlib cache as `.sum`). The seed itself is a lazy value that only the builder or a
whole-program fallback forces.

## When the split is not allowed

`layer_ineligible` and the builder refuse, and the check is whole-program, when:

- two top-level modules have the same name;
- a dependency module and a non-dependency module are in one strongly connected group of the
  module order (they depend on each other);
- a dependency module refers to a project module or to the entry module (the complete reference
  graph of `Typecheck_reorder.module_refs_in_decls ~deep:true`);
- a dependency module has a type error when checked with only the stdlib and the other
  dependencies in scope;
- the check of the dependencies printed anything (a debug dump);
- the stdlib seed is not in use (a project file shadows a stdlib module);
- this process typechecked the stdlib itself (first run after a compiler or stdlib change): that
  check leaves entries in tables no later check resets;
- a variable is set under which the typechecker prints or checks differently
  (`Stage_typecheck.bypass_env`).

## Why the result is the same as a whole-program check

Two things differ from a whole-program check, and only these two.

1. **Order.** A whole-program check interleaves dependency and project modules (measured on
   forgepm: no prefix of either the declaration list or the check order is dependency-only). The
   layered check does all of `L` first. Relative order inside `L` and inside `R` is kept. Since no
   module of `L` refers to a module of `R`, and no group spans the two, this is another valid
   dependency order of the same graph.
2. **Pass 1 scope.** A whole-program check pre-binds every module's public names before checking
   any body, so a dependency body is checked with the project's names in scope. The layered check
   pre-binds `L`, checks `L`, then pre-binds `R`. A dependency body cannot name a project module
   (checked above), so the only way it could see the difference is a bare type, constructor or
   record name that the project also declares. The nominal identities (which decide what a bare
   type name means) are still computed over the whole program, and are in the key.

Neither is proved equivalent in general. The evidence:

- `=verify` compares the two checks line by line. On forgepm: 406,481 lines for `march check`
  and 404,502 for the compile, identical.
- forgepm's LLVM IR is byte-identical with layers on and off, except the build hash in the
  hot-reload manifest (see "Known difference").
- The first version of this design let each side compute its own module order. `=verify` found
  a difference on forgepm's `march check`: 16 phantom bindings (`Conduit.Auth.*`), a re-export
  that exists or not depending on which of two modules is checked first. Keeping the
  whole-program order on each side removed it. The order-dependence itself is older than this
  work and is filed as `specs/todos/2026-12-26-phantom-sibling-reexport-is-order-dependent.md`.

## What a layer holds

One `Marshal` value (`layer_capture`): the environment after `L`, the type map, the diagnostics
so far, and every module-level table of the typechecker that pass 1 or pass 2 fills and a later
step reads. One value, so sharing survives: a type variable in a scheme is the same cell as in
the type-map entries that mention it, and a later unification updates both, as it does in a
whole-program check. Import-tracker closures are stored too (`Marshal.Closures`; the key names the
compiler binary).

Tables that only an end-of-check sweep fills are not stored: the sweeps run after the install.

`test/test_typecheck_layer.ml` ("every mutable cell of the typechecker is classified") reads
`lib/typecheck/*.ml` and fails on a module-level `ref` or `Hashtbl` that is not listed there as
layer state, key input, or neither with a reason. A new cell cannot be added without deciding.

## The key

The key is the digest of two halves. A layer is used only when every field matches.

**Driver half** (`Stage_typecheck.full_key`):

| Field | Why |
|---|---|
| store version | the file format |
| compiler identity (digest of the executable) | the layer is a `Marshal` of this compiler's types and code pointers |
| stdlib seed identity, target family (native or JS) | the layer is checked on that seed |
| working directory | relative paths in spans |
| command line, without the `-o` path | every flag |
| every `MARCH_*` variable, except this feature's own switches | every switch the typechecker reads, and `MARCH_LIB_PATH`'s order, without a list to keep current |
| dependency-grants digest | grants and edges in force |
| each dependency root, each dependency file's path as given and its real path | a symlink retargeted to other files |

**Check half** (`Typecheck.layer_key`):

| Field | Why |
|---|---|
| the dependency declarations, as the typechecker receives them | their content, their spans (file, line, column), and their order in the declaration list |
| the order they are checked in | it comes from the whole program's module graph |
| entry module name; the context fields a check starts with | they are in scope while `L` is checked |
| next type-variable id | the layer's ids start there |
| the nominal-identity tables, minus entries at project spans | what a type name in a dependency resolves to |
| private constructors of the program | read during pass 2 |
| tables no check resets (constructor order, protocol tables from desugaring) | process history |
| driver-set cells (`cap_strict_ceiling`, `test_build`, the stdlib file list and roots, ...) | read during pass 2 |

Consequences. Editing a dependency source, changing the order of the dependency roots, a typing
flag, or the compiler: miss. Moving a checkout: miss (paths). Editing a project body, adding
lines to a project file: hit. Adding or renaming a type in the project: miss (the nominal
tables), then the usual two builds.

## Diagnostics from dependency code

Warnings in dependency files are part of the layer and are re-emitted on every hit. Their spans
are the ones in the dependency declarations, which are in the key, so a layer is only ever used
where its paths are the current ones.

## Concurrency and the store

`~/.march/cas/tclayers-v1/<key>.layer`, `<key>.refused`, `<slot>.slot`. Files are written to a
temporary name and renamed. `forge build` runs `march check` and the compile side by side; their
command lines differ, so they have different keys. Two builds of the same key at once both
build, and both renames succeed. The store is trimmed, least recently used first, after each
store.

## Known difference: the post-TIR hash

Lowering names an unsolved type variable by its number (`Tir.TVar "_<id>"`,
`lib/tir/lower_types.ml`), and the content hash of a function covers that name. Checking
dependencies first numbers variables differently, so per-function hashes, the post-TIR cache key
and the `cas_hash` line of a hot-reload manifest differ between a build with layers and one
without. The emitted code does not. `MARCH_TYPECHECK_LAYERS=0` is in the build-cache key
(`Stage_typecheck.cas_tag`) so the two never share an artifact. Filed:
`specs/todos/2026-12-26-tir-hash-sees-type-variable-numbers.md`.

## The project's own modules

The layer covers the dependencies. `specs/features/typecheck-module-store.md` (opt-in) keeps the
results of the project's modules on top of it.

## Where the layer does not apply

The LSP, the REPL, the JIT, `march test`'s per-file checks and `forge search` call the
typechecker without `?layer` and are unchanged.
