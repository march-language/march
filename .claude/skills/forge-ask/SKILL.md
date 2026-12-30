---
name: forge-ask
description: Answer a question about a whole March project from the compiler's facts instead of by reading source. Use for dead or unreachable code, who reaches what, why a capability or dependency is needed, what a dependency upgrade would break, which tests a change affects, which actors can deadlock, the smallest grant for a dependency, or a rule the project must keep (such as "only module X may call Y").
---

# Ask forge about a project

`forge` answers whole-project questions with Datalog rules over facts from the typechecker. The
answer covers every module, follows calls through dependencies and interface methods, and comes
with a call chain or a proof. Reading or grepping the source does not: it misses functions passed
as values, impl methods, and same-named functions in other modules.

**Run the command first, then read only the code it names.** Run it in the directory with
`forge.toml`. None of these runs the program, except `forge test`.

| Question | Command |
|---|---|
| Why can't I upgrade a dependency? Who pins it? | `forge outdated` |
| What would another version of a dependency break or change? | `forge impact PKG` (`--to VERSION`, `--path DIR`) |
| Which code needs a capability, and how does `main` get to it? | `forge facts --why-cap IO.Network` (`--from Mod.fn`) |
| Which functions are dead? Who can reach `F`? What does `F` reach? | `forge facts --rules FILE GOAL` (recipes below) |
| Can actors deadlock? Which messages or actors are unused? | `forge facts --actors` |
| Which tests can my change affect? | `forge test --affected --explain` |
| Why is this package in the build? | `forge why PKG`; cycles: `forge tree --cycles` |
| Which dependencies hold a capability? | `forge audit --why IO.Network` |
| After an upgrade, which of my calls reach something new? | `forge audit --paths` |
| What is the least authority each dependency needs? | `forge audit --narrow` (`--apply` writes it) |
| Keep a rule true from now on | `rules.dl` in the project root, run by `forge check` |

For one name's direct callers, `forge search --callers NAME` is enough. For one file with no
`forge.toml`, `march facts FILE` prints the same facts without the package ones.

## Recipes for `--rules`

Write the rules to a scratch file, not into the project, unless the user wants to keep them.

```
% dead code: forge facts --rules q.dl 'dead(F)'
reached("App.main").
reached(G) :- reached(F), refs(F, G).
dead(F) :- fn(F, user, _), not reached(F).

% everything that reaches one function: forge facts --rules q.dl 'above(F)'
above(F) :- refs(F, "Store.save").
above(F) :- refs(F, G), above(G).

% calls between packages: forge facts --rules q.dl 'crosses(F, G, P, Q)'
crosses(F, G, P, Q) :- refs(F, G), fn(F, user, M), fn(G, user, N),
                       module_pkg(M, P), module_pkg(N, Q), P != Q.
```

Add `--explain` for the proof of each answer. `forge facts` alone prints every fact; the main
ones are:

| Fact | Meaning |
|---|---|
| `fn(F, ORIGIN, MODULE)` | a function; `ORIGIN` is `user` (yours or a dependency's), `stdlib` or `synthetic` |
| `refs(F, G)` | `F`'s body names `G` |
| `cap(F, C)` | `F`'s own code needs capability `C` |
| `at(F, FILE, LINE)` | where `F` is declared |
| `module_pkg(M, P)`, `depends(P, Q)` | the package of a module; a dependency |

- A capital letter starts a variable. Quote a name that starts with one: `"App.main"`.
- Functions are `Mod.fn`. In a library, name its public functions as the start, not `main`.
- `dead` also lists functions of dependencies. Join `module_pkg(M, shop)` to keep your own.
- Test files are not in the facts, so a function that only a test calls is `dead`. Say so.

## A rule the project must keep

`forge check` runs `rules.dl` in the project root. Every relation named `violation` or
`violation_...` must be empty; each answer fails the check and is printed with its proof.

```
% only Billing may call netlib
violation_netlib(F, G) :- refs(F, G), fn(F, user, M), fn(G, user, N),
                          module_pkg(M, shop), module_pkg(N, netlib), M != "Billing".
```

Break it once on purpose and see `forge check` fail before you call it done. `forge build` does
not run the rules.

## Reading the answers

- `forge impact` lists what stops compiling, new warnings (a missed constructor panics at run
  time), and code that compiles but runs changed code. The last list says the code differs, not
  that the result does. Exit status 1 means something breaks.
- `forge test --affected` runs everything until it has a record, which the first
  `forge test --affected` makes. Start with it, before you edit.
- "This may not be everything" means a call through a value the compiler could not trace. Pass
  that on; do not report the list as complete.
- `needs the forge-march program` in an error: run a full `dune build` in the compiler repo, or
  set `FORGE_MARCH_BIN`.

Full reference: `docs/datalog-tooling.md` (a tour, and how to write rules), `docs/tooling.md`
("Program facts", "Upgrade Impact"), `docs/datalog.md` (the engine as a library).
