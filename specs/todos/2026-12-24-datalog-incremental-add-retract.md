# Datalog: add and retract facts without a full re-run

`March_datalog.Datalog.run` evaluates from scratch. A client that changes one
fact (an editor, a watch loop) pays for the whole fixpoint again.

Wanted: `add`, `retract` and a way to observe the change in derived
relations. Adding to a negation-free program is the easy case: seed the delta
with the new facts and resume the semi-naive loop. Retraction, and any change
below a negation, needs either delete-and-rederive or counting.

Decide the API before the second client is written, because it changes what a
`db` is (today it is a finished result, not a live object).
