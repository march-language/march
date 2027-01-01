`[P3]` **A module that uses another module's refined types is not stored**

`specs/features/typecheck-module-store.md`, "What is not stored". A refinement type carries its predicate
as syntax, with positions in the file that declares it. A module that mentions such a type holds those
positions in its expression types, they go stale when a line is added in the other file, and so the
module is checked on every build. On forgepm this is 6 of the 7 groups that are not stored.

A predicate's positions could be stored as (declaration, offset in it) and looked up again, as a
callee's position in a discarded capability result already is. Or positions could be taken out of
predicates when a type leaves its module, if no message or proof needs them.
