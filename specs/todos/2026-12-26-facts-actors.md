# Facts: what actors send and spawn

**Logged:** 2026-12-26. Follows `specs/progress/2026-12-26-facts-obligations.md`.

Wanted: `sends(F, Actor, Message)` and `spawns(F, Actor)`. Today a spawn shows
only as `refs F Mod.Actor`, and the handlers as
`refs Mod.Actor Mod.Actor_Message`. What the typechecker keeps about sends
has not been read. A cycle of `Actor.call`s that can deadlock is the question
these would answer.

Also open: a comparison of `refs` with the `forge search --callers` index.
