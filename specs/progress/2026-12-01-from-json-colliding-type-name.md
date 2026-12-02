# Compiled `from_json` on a type whose short name is shared

**Landed:** 2026-12-01

## What was wrong

A `derive Json` type whose short name any other declaration shares
(`Collision_set`) could not be decoded in a compiled program:

    error: ambiguous interface-method call to `JsonFrom$State.from_json`:
    2 implementations are in scope (JsonFrom$Msg.from_json,
    JsonFrom$IslandCounter.State.from_json) ...

The typechecker records a `from_json` call site's target by short name, and
`Lower_expr` rewrote the call to `JsonFrom$State.from_json`.  Lowering had
registered the impl under the module-qualified name, so the rewritten call named
nothing, fell through to interface dispatch on the `JsonValue` argument, and was
ambiguous as soon as a second decoder was in scope.  The interpreter keys its
impl table by short name, so it ran the same program correctly.

The collision needs no second `derive Json`: the stdlib's `Swim`,
`SwimDriver` and `DistSupervisor` each declare a `State`, so any island with
the natural `type State` was affected.

## Fix

`Lower.collect_json_decoder_aliases` maps the bare symbol to the qualified one
before any function is lowered (a derived decoder body calls other decoders, so
the map cannot be filled as impls are visited), and `Lower_expr` applies it to
the rewritten call.  A bare symbol that names a real impl, or stands for more
than one qualified impl, is left alone.  The impl naming rule is now one
function, `impl_symbol_type_name`, shared by the pre-pass and
`collect_iface_impls`.

A variant has the converse problem at the top level.  The typechecker gives a
variant with a reserved name (`Event`, which `JsonStream` also declares) its
own identity, `App.Event` for one declared in the entry module, and recorded
that; the impl is `JsonFrom$Event`.
`Typecheck_nominal.path_name_of_identity` turns the identity back into the
entry-relative path name before it is recorded.

`to_json` was unaffected: it dispatches on its argument's type.

Test: `test/native/from_json_colliding_name.march` (record, event decoder,
variants nested and at the top level), an interpreter/compiled parity rule in `test/dune`.

## Not covered

A `derive Json` type with a field of another derived type did not decode,
whatever the names; that is march#1381.
