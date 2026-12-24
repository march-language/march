# Datalog: add and retract facts without a full re-run

`March_datalog.Datalog.run` evaluates from scratch. A client that changes one
fact (an editor, a watch loop) pays for the whole fixpoint again.

Wanted: `add`, `retract` and a way to observe the change in derived
relations. Adding to a negation-free program is the easy case: seed the delta
with the new facts and resume the semi-naive loop. Retraction, and any change
below a negation, needs either delete-and-rederive or counting.

Decide the API before the second client is written, because it changes what a
`db` is (today it is a finished result, not a live object).

## Done

`Datalog.add` and `Datalog.retract` change a `db` in place and return a
`change` (`added`, `removed`: given and derived facts, sorted).

- **No negation and no lattice.** `add` seeds the delta with the new facts and
  continues the semi-naive loop, with every positive atom a candidate for the
  delta. `retract` is delete-and-re-derive: mark every fact with some
  derivation through a retracted fact, remove the marked facts, put back each
  one that is still given or that a rule derives from what is left (the body
  is run with the head's variables already bound), then continue the fixpoint
  from those.
- **Otherwise** the database is evaluated again from nothing and the two
  states are compared. Open item: `datalog-incremental-under-negation`.

Provenance stays exact under `All`: a property test compares every fact's set
of derivations with a fresh run after each step.

Measured on the 500-node chain closure (125,250 facts): adding one edge at the
end takes 1 ms; retracting the middle edge (62,751 facts removed) takes 0.24 s,
about the cost of the fresh run.

There is no subscribe call. The `change` a call returns is the notification.
