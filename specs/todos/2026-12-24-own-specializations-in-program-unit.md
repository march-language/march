# Ownership specializations of stdlib functions land in the program's unit

Logged 2026-12-24, from the unit-stability test (`test/test_unit_stability.ml`).

## What happens

Under `MARCH_UNITS=provenance` the ownership specialization of a stdlib
function (`List.all…$own0`, `Bytes.length$own0`, `Crypto.diff_count$own0_1`)
is emitted in the program's unit, not the stdlib's. For
`examples/topology_app` that is 60 of the 324 functions in the program's unit.

String constants number per unit. So a one-line edit to the program renumbers
the constants in every one of these functions that has one (an overflow
message, a panic text), and its text changes although nothing it does changed.

## Why it matters

The stdlib's unit is still byte for byte the same after a program edit, so the
object store reuses it. The cost is in the program's unit only: it is larger
than it needs to be, and the `functions changed` pins move when a stdlib
function gains or loses an `$own` specialization. That happened once already:
lifting the nested loop out of `Crypto.secure_compare` added two such
functions and moved the `body` and `string` pins by two.

## What to try

Record the origin of an `$own` specialization as the origin of the function it
specializes, when the specialization depends on nothing from the program. A
specialization made for a program callback (the `…$hspec$…__lam0_…$own0`
names) must stay in the program's unit.

## Done when

The stdlib-only `$own` functions of `examples/topology_app` are in the
stdlib's unit, a program edit leaves that unit unchanged, and the provenance
pins in `test/test_unit_stability.ml` go down.
