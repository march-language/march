# Concurrency laws: Swim acks and the NodeQueue wait line (2026-12-24)

## Why

Message handlers must give the same result when the network duplicates, delays or reorders a
message. That is a property of a pure transition function, so a lemma can state it.

## What

### `stdlib/swim.march`

The probe logic is factored out of `begin_period`, `on_ack` and `ack_overdue` into three private
functions over `Option(Probe)`: `fresh_probe`, `ack_probe`, `probe_overdue`. The public functions
call them and return the same values as before. The laws are stated on these, not on `State`:
`State` is also a type name in `DistSupervisor` and `SwimDriver`, and the checker refuses a
predicate over a type name it cannot tell apart (`refinement_unchecked`).

- `ack_probe_idempotent`: a duplicate ack changes nothing.
- `ack_probe_commutes`: two acks have the same effect in either order.
- `stale_ack_ignored`: an ack from a node the probe does not target changes nothing, so an ack
  left over from an earlier period cannot acknowledge the new probe.
- `acked_never_overdue`: a probe acked by its target is never overdue, at any later clock value
  and any timeout.
- `ack_never_makes_overdue`: an ack cannot turn a probe that was not overdue into an overdue one.
- `overdue_is_stable`: an overdue probe stays overdue as the clock advances.

### `stdlib/node_queue.march`

- `line_size_join`: joining the line of blocked callers adds exactly one caller.
- `line_answer_waiting`: deciding an answer takes at most one caller out of the waiting part and
  never leaves a negative count.
- `fits_when_empty`: a frame is always admitted to an empty queue, whatever its size, so an
  oversized frame cannot wait for ever.
- `fits_monotone`: a shorter queue admits whatever a longer one does.

## Tests

`impl_mutation_tests` in `test/test_refine_stdlib_list.ml`: two more mutants. An `ack_probe` that
accepts an ack from any node breaks `stale_ack_ignored`; a `probe_overdue` that ignores `acked`
breaks `acked_never_overdue`. The manifest-admission case lists the new lemmas.
`test/stdlib/test_swim.march` and `test_swim_driver.march` pass unchanged.

## Not done, and why

Added to `specs/todos/2026-12-24-lemma-blockers-bitwise-simd-map.md`: the merge laws of
`CRDT` and `VectorClock`, state-level `Swim` laws, and `line_size(line_answer(l, ok)) ==
line_size(l)`.
