# `from_json` on a derived type that holds another derived type

**Landed:** 2026-12-01

## What was wrong

`derive Json` on a type with a field (or variant argument) of another derived
type generated a decoder that could not decode it:

- **Interpreted:** `DecodeError("missing field", [JPathField("inner"),
  JPathField("inner")])`.  The nested call ran whichever type had derived Json
  last.
- **Compiled:** "ambiguous interface-method call to `from_json`".

Reproduced on 0.7.0 and 0.8.0.  `to_json` dispatches on its argument and was
unaffected, which is all `nested_derive_json.march` covers.

## Cause

`from_json` dispatches on its result type, which
`Typecheck_caps.check_json_cap_sites` reads once the module is solved and
records per call site.  In the generated body the nested call's result was
bound to a pattern variable whose only later use was building a structural
record or a constructor.  A record literal names no type, so the variable was
still unsolved at the sweep and nothing was recorded.

## Fix

`Desugar_derive` annotates the decoded value with the declared type of the field
or argument it fills, in both `decode_value_at` and
`decode_field_from_events`.

Test: `test/native/nested_derive_from_json.march`, an interpreter/compiled
parity rule in `test/dune`.

## Not covered

- Container fields (`List(T)`, `Option(T)`) have no Json codec at all, in
  either direction.
- A nested type whose short name another declaration shares also needs
  march#1380 to build compiled.
