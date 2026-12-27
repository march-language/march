# Facts: what actors send, call and spawn

Done 2026-12-27. Filed 2026-12-26.

`march facts` has seven new relations (`lib/typecheck/actor_facts.ml`):
`actor`, `handler`, `spawns`, `supervises`, `sends`, `calls`, `makes`.
`forge facts --actors` answers three questions with rules over them
(`forge/march/actors.march`): cycles of `Actor.call`, messages no code makes,
actors no code starts.

## Which actor a message is for

Not from the pid: `Pid(a)` carries the actor's state type, and two actors may
have the same. The message's type is `<Actor>_Msg` (or `Request(<Actor>_Msg,
T)` for a call), so the actor comes from there. Two files may declare the same
actor name; then the message name, the module written before it and the
caller's module narrow it, and what is still ambiguous gives a fact for each.
`?` stands for what the source does not say.

`makes` is separate from `sends` because a message can be built in one place
and sent in another.

## What counts as waiting

A handler waits for `B` if it, or code it runs on the same process, calls `B`.
A `spawn` runs the new actor's `init` on the spot but its handlers on the new
process, so the walk follows `refs` except from an actor to its handlers.

## A capability hole found on the way

`Calls.spawned_actor_names` matched `spawn(A)` only. `spawn(A, x)` was not an
edge of the reference graph, so `check_main_grant` never charged `A`'s
handlers: a `main` with `needs IO.Console, IO.Spawn` compiled and wrote a
file. Fixed there; `test_actor_spawned_with_init_args_is_charged`.

## Evidence

`forge/test/test_facts.ml`: eight generated programs of five actors, with the
facts and all three answers equal to plain closures over the model; and the
cases the generator leaves out (a name two files share, a generic sender, a
supervisor, `on_stop`, `import Actor`, an `app`). Five deliberate breaks of
the rules each turn it red. A program with a reported cycle was run: the inner
call timed out after its 500 ms, as the report says.

## Limits

- Actors as declared, not processes: a tree of one actor is a cycle.
- No order between calls.
- Generic senders and calls through untraced function values are listed as not
  followed.
