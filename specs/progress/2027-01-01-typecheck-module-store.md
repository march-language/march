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

**Found on the way**

- The entry-module reference check takes about 1 s of every `march check` on forgepm
  (`specs/todos/2027-01-01-entry-reference-check-walks-the-program-per-entry.md`).
- `forge clean --cas` runs a March program that did not know about the stores under `~/.march/cas`. Fixed.
- forgepm does not build with this compiler: `Forgepm` imports `Forge.Migrate`, which has a `main`, and a
  program may no longer use another program's entry module. The measurements are from a copy in which that
  `main` is renamed.
