# A nested module's impl method was charged to the entry module

**Logged:** 2026-12-01 · **Status:** done

## Problem

The TIR name of an impl method (`Storage$Store.fetch_next`) carries no module
prefix, so `Cap_attrib.owner_of` resolved a nested module's impl method (and
the lambdas lifted from it) to the entry module. Under `march check` the entry
is the synthetic `LibCheck`, which declares nothing, so an app depending on a
correctly declared library failed with "Module `LibCheck` uses `IO.Clock` but
does not declare `needs IO.Clock`" (conduit's `impl Storage(Store)`, checked
by forgepm). The same gap let an entry module's `needs` cover, or be asked to
cover, a use its nested module made.

## Change

`Lower.collect_iface_impls` records a non-stdlib nested impl method's declaring
module in `Handler_owner` (the table actor handlers already use), and
`Cap_attrib.owner_of` also looks up the unspecialized name of a generic impl
method. `Net_scope.source_phrase` no longer reads a recorded impl name as an
actor handler.

Tests (`test/test_cap_ceiling.ml`): `march check` accepts a declared nested
module's impl method and, undeclared, names that module.
