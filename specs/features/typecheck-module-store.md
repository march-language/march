# The store of typechecked project modules

After a small edit, most of a project's modules typecheck to the same result as before. The compiler
can keep each module's result on disk and check again only what the edit can reach.

This works on top of the dependency layer (`specs/features/typecheck-layer.md`): the layer covers the
dependencies, this store the project's own modules. It is **opt-in**. Package R3 of
`specs/plans/2026-12-29-resident-compiler-plan.md`; the experiment behind it is
`specs/plans/audits/2026-12-29-interface-cutoff.md`.

## Where the code is

| Part | File |
|---|---|
| The record of what a check writes | `lib/typecheck/typecheck_journal.ml` |
| Hash text, environment difference, renumbering, file format | `lib/typecheck/typecheck_modstore.ml` |
| What a result holds, the keys, taking and making one | `lib/typecheck/typecheck.ml`, "The module store" (`check_decls_stored`) |
| The files | `lib/cas/tc_module_store.ml` |
| The switch, verify mode | `bin/stage_typecheck.ml` |
| Which builds use it | `bin/main.ml` (the two calls of `Stage_typecheck.check`) |
| Tests | `test/test_typecheck_modules.ml` (suite `compiler`, group `typecheck-modules`) |

## Switches

| Variable | Effect |
|---|---|
| `MARCH_TYPECHECK_MODULES=1` | Use the store. Unset or anything else: off. |
| `MARCH_TYPECHECK_MODULES=verify` | Use it, run a full check as well in a second process, and exit 3 if they differ in anything. |
| `MARCH_TYPECHECK_MODULES_DEBUG=1` | One `[tcmodule]` line per module group on stderr: `reused M`, `checked M: <why>`, `not stored M: <why>`. |
| `MARCH_TYPECHECK_MODULES_MAX_MB=N` | Size limit of the store (default 64). |

`forge clean --cas` empties it.

It is used by a plain dev `march --compile` and by `march check`, when a dependency layer is in use.
`--release`, `--opt`, `--test`, `--hot-reload`, `--compile-so`, JS and WASM builds, `--emit-core-ast`,
`--emit-llvm`, `--check`, `march caps` and `march facts` check every module.

## The idea: do the same writes again

Checking a module does three things that outlast it: it returns a larger environment, it writes to
about forty shared tables, and it adds to about twenty shared lists. A stored result is a record of
those, and using it means doing them again, in the place in the checking order where the module is.

So a reused module leaves the checker in **the same state** as a checked one, not in an equivalent
one. In particular:

- **Diagnostics** come out in the same order.
- **Type variables have the same numbers.** The lowered program spells an unsolved variable by its
  number, so the numbers reach function hashes and cache keys
  (`specs/todos/2026-12-26-tir-hash-sees-type-variable-numbers.md`). A stored result says "the 12th
  variable made while this module was checked", not "variable 141,904". Reading it back gives the
  number a full check would have given. The IR, the hashes and the object-store keys are then the
  same too, and no cache has to know whether the store was used.

Whatever cannot be recorded exactly is **not stored**. The module is checked on every build, which is
always right.

## When a stored result is used

Modules that depend on each other in a cycle are one group, as in the checker. A group's file is named
by the digest of:

| | covers |
|---|---|
| the dependency layer's full key | compiler, command line, `MARCH_*` variables, working directory, dependencies, grants |
| the group's source, with positions | any edit to it |
| the types, constructors, records, interfaces, impl heads, actors' messages, `extern`s and signatures of **every** project module, and the list of modules | a change to any of them checks everything again |

The file's header then holds a digest of what the group read beyond that, and the names needed to work
it out again. It must match:

- the **interface** of each module it mentions. A name counts if it could mean the module under any
  lookup rule: `C.f` written in `App.B` also mentions `App.C` (`lexical_lookup`). A new lookup rule in
  the checker needs a matching case in `deps_of`, or a stale result is used;
- what the modules before it left **for everyone**;
- for each capability it `needs`, whether any earlier module declares it (the unused-`needs` warning
  asks that of every module, imported or not).

### A module's interface

For each public name: its type with variables lettered by position, its arity, the arity it calls its
callbacks with, its `@[net_dest]` parameter, and **every capability it reaches** through any number of
calls. For the module: its `needs`, its deprecation messages, and whether it has private members.

Left out, because only error messages show them: positions, variable numbers, names of private
functions. A module with an error is never stored.

So a body edit keeps the interface unless it changes an inferred type or what a function can do.

### What is left for everyone

Names of module-level `let`s, always-linear types, proof capabilities, and, for a module with impls or
actors, what those reach. These live in flat tables that any module reads. Adding a module-level `let`
therefore rechecks the modules after it.

## What is not stored

| a group that | why |
|---|---|
| has an error | messages mention names and positions of other modules |
| holds a position in another project file | the position goes stale when a line is added there. Mostly types with a refinement from another module: the predicate is syntax with positions |
| declares `cap no_panic`, `pure`, `no_extern` or `deterministic` | the check reads the bodies of what the module calls |
| declares a protocol or uses session channels | their tables are not recorded |
| uses a function before it is checked, outside its group | its type is settled later |
| unfolds a record whose short name two modules declare | the entry holds the whole environment |
| shares its file with another group | positions cannot be told apart |

On forgepm that is 7 of 105 groups.

Callees are the one kind of foreign position that is stored: the record of a discarded
`Result(_, CapError)` points at the called function's definition. It is stored as the function's name
and looked up again.

## The file

`~/.march/cas/tcmodules-v1/<digest>.module`: a line naming the format, an MD5 of the rest, then the
header and the result as two `Marshal` values. The MD5 is checked first, because reading a damaged
`Marshal` value can crash the process. A file that is missing, cut off or altered means a full check
of that group. Files are written under a temporary name and renamed, so two builds can run at once. The
compile and `march check` have different command lines, so they have different files.

No closure is stored. `Marshal` refuses one, so a new kind of value that holds a closure turns into
"not stored" and not into a wrong answer.

## Verify mode

`verify` runs the check that uses the store in this process and a full one in a child, and compares
every diagnostic in order, every entry of every table and list, and the environment, with variables by
number: about a million lines on forgepm. They compare a digest first and write the lines out only when
it differs. Run it when a build misbehaves with the store on and not with it off.

## When you change the typechecker

- **A new table, `ref` or `env` field** that a check writes and something later reads: add it to
  `store_tables` or `store_lists`. The test "every mutable cell ... is classified" fails until it is
  there or excused. A new `env` field that a module exports makes `env_delta` refuse every group until
  it is added: slow, not wrong.
- **A new read of another module** (a table or an `env` field that another module fills): this is the
  one thing nothing catches by itself. Put what is read into `module_interface` if only modules that
  mention the other one can read it, and into `module_global` if any module can. Then add an edit to
  `needed` in `test/test_typecheck_modules.ml`, which shows that leaving it out is noticed.
- **A write to a shared table from a file that does not open `Typecheck_journal`** is not recorded.

## Known costs

- Adding, removing or renaming a module, or changing any type, checks every project module once.
- One result is kept per source text. Undoing a change to an interface checks the modules that use it
  again.
- A project without dependencies has no layer, and so no store
  (`specs/todos/2027-01-01-module-store-needs-a-dependency-layer.md`).
