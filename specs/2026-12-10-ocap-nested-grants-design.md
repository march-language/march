# Grants written in a dependency's own `forge.toml`

Status: design, waiting for review. Nothing is built.
Todo: `specs/todos/2026-11-22-ocap-nested-manifest-grants.md`.
Builds on: `specs/2026-11-09-dependency-grants-and-restrict-design.md` (dependency grants).

## The problem

Your app uses package A, and A uses package B. A's author doesn't fully trust B, so A's
`forge.toml` says:

```toml
[deps]
b = { git = "...", grant = ["IO.FileRead"] }
```

When A is the project being built, that works. When your app is the project, the line is
ignored: only the root project's grants apply, and `forge audit` reports A's as "not applied".
So A's protection disappears exactly when A is shipped.

## What it will do

A's grant for B limits **B's code when A calls it**. It does not limit your app's own calls into
B, because you never agreed to that.

| Call | Limited by A's grant for B? |
|---|---|
| A calls `B.f` | yes |
| your app calls `B.f` | no |
| A calls C, and C calls `B.f` | no: A's line is about A's own calls; A can grant C to limit that |
| A takes `B.f` as a value, and your app calls it | yes: it was taken in A |
| your app passes `B.f` to A, and A calls it | no: it was taken in your app |
| `B.f` calls a function A passed it | that function keeps A's authority, as today |

A grant only ever narrows. If your app also grants B, a call from A is held to both. A can't use
its line to give B, or itself, anything.

## How it is enforced

**At compile time.** One check per pair (A, B): everything A's calls into B can reach must fit
A's grant for B. Otherwise it is a `dep_grant_exceeded` error, pointing at the line in A's `forge.toml`.
It uses the same reach as today's check, including Task 6's rule that a method call counts every
impl it might run.

**At run time.** A call written in A to `B.f` goes through a wrapper, `B.f$edge$A`, that enters
A's grant around the call. A `B.f` taken as a value in A is wrapped where it is taken. A lambda
counts as the function that contains it. The wrapper is left out when the compile-time check
proves the call stays within the grant, by the same rule as today's frames.

**What the run-time half misses.** A call through an interface method gets no wrapper: when the
wrappers are added, the compiler does not yet know which impl runs. Only the compile-time check
covers it. The interpreter does the same, so every mode agrees.

## What changes

- **Grants file.** Existing lines keep their meaning. Two kinds of line are added: a nested grant
  (which also names the granting package) and the location of a granting package that has no
  grant of its own, so its code can be recognised. Files with only today's lines parse as before.
- **forge** writes the nested lines and `forge audit` reports these grants as applied. Packages
  are matched by where they are installed, not by name, since A may call B something else.
- **Compiler.** The proof that lets a frame be dropped is recorded per pair (A, B), not per
  function: `B.f` can fit the app's grant for B and not A's.
- **All five ways of running** (interpreter, compiled, `--jit`, REPL, JS).
- **No cost** to a build with no nested grants: its compiled output must be byte-identical.
  With one, a call from A into B that isn't proven costs a frame, and is no longer a tail call.

## Out of scope

Your app granting a transitive dependency directly (limiting B, which you don't list).

## Decided: a broken nested grant is a build error

Decided by the user, 2026-12-10. If A's grant for B is broken in your build, the build fails,
even though the line is in A's `forge.toml` and you can't edit it.

It can happen without anyone changing your app or A: B releases a version that does more, and
your build picks it up. That is the case the grant exists for. You can pin the older B, or
update A. A warning would only move the failure to run time, where the frame refuses the call.

## Build order

Each step is tested before the next: grants-file format; forge writer and audit; compile-time
check; interpreter; compiled, JIT, REPL and JS; docs and changelog. Two shared fixtures must give
the same answer in all five modes: A's call into B is refused while the app's own call runs, and
a B function taken as a value in A is refused when the app calls it.
