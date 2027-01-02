**The store of typechecked project modules**

R3 of `specs/plans/2026-12-29-resident-compiler-plan.md`. Design and limits:
`specs/features/typecheck-module-store.md`. Opt-in: `MARCH_TYPECHECK_MODULES=1`.

**What is different from the S1 experiment** (`specs/plans/audits/2026-12-29-interface-cutoff.md`)

- *Type-variable numbers.* S1 started each build's counter above every stored number. Two things are wrong
  with that. The placeholders of pass 1 are numbered before the stored results are read, so a build with
  more functions than the last could reuse a stored number. And the numbers of a reusing build differ from
  a full one's, which reaches function hashes and cache keys. Here a stored number is relative to what
  made it and is put back as the number a full check gives today.
- *Reads S1 did not list.* The unused-`needs` check asks whether **any** earlier module declares a
  capability. Names of module-level `let`s are one flat table, so a `let` in one module can change a
  warning in another that does not import it. A module nested in another can be imported by its short name.
- *Functions still bound to their placeholder.* A name's type can be known while the environment still holds
  the variable pass 1 gave it. Hashing that variable hides the type. The interface uses the final type.
- *What a module writes.* S1 compared each table before and after. A module that writes a value that is
  already there is then not seen to write it, and the entry is lost when the module that wrote it first
  changes. Writes are recorded as they happen instead.
- *Record home definitions* hold the scope of the first module that unfolds the record. S1 put the scope
  after the module in its place. Groups that do this are not stored.

**A change to the checker.** What an actor's handlers ask of their types (`state.value + n` needs a number)
was left pending and decided at the end of the next function, in the next module if the actor came last. It
is decided with the actor now. Otherwise neither the actor's module nor the one after it could be stored.

**Measured** on a copy of forgepm (105 modules), Linux, 4 cores, dev build, alternating runs, median (range):

| | off | on |
|---|---|---|
| typecheck stage of a compile, body edit (6 each) | 4.70 s (4.42-5.65) | 2.83 s (2.59-3.20) |
| `forge build`, body edit (14 each) | 21.3 s (19.1-28.8) | 19.9 s (17.2-24.1) |
| its compile | 20.2 s (17.4-22.5) | 18.2 s (16.3-21.6) |
| its `march check` | 20.5 s (19.0-28.6) | 18.9 s (16.7-23.9) |
| `forge build`, signature edit (7 each) | 19.0 s (18.5-20.4) | 17.2 s (16.6-17.9) |
| its compile | 17.2 s (16.8-20.3) | 16.1 s (15.6-17.5) |
| its `march check` | 18.8 s (18.3-19.8) | 17.0 s (16.4-17.7) |
| `forge build` with an empty store (5 each) | 20.6 s (19.3-24.2) | 23.8 s (20.8-28.0) |

The machine was noisy during the body edits. Compared run by run with the one beside it, reuse saved 1.9 s
(median of 14 pairs; it lost in 2 of them), and 2.0 s on a signature edit (7 of 7). Filling the store
costs 2.5 s once: about 1 s of typecheck, in both the compile and the check beside it. The store takes 7 MB.

**Found on the way**

- The entry-module reference check takes about 1 s of every `march check` on forgepm
  (`specs/todos/2027-01-01-entry-reference-check-walks-the-program-per-entry.md`).
- `forge clean --cas` runs a March program that did not know about the stores under `~/.march/cas`. Fixed.
- forgepm does not build with this compiler: `Forgepm` imports `Forge.Migrate`, which has a `main`, and a
  program may no longer use another program's entry module. The measurements are from a copy in which that
  `main` is renamed.
