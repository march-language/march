# The certificate-free part of the reflection analysis runs once per pass, not once per check

**Filed:** 2026-12-26, from the third A2 profile
(`specs/progress/2026-12-26-refine-install-shared-analysis.md`).

`Refine_reflect.install` runs in each pass of `Refine_check.check_module`. Since 2026-12-26 its
two analyses share the part that reads no certificate (`Refine_reflect.analyze_multi`), but a
two-pass check still computes that part twice, once per pass, from the same module, the same
termination graph (`pass_memo`) and the same type map. On forgepm it is about 0.25 s per pass
of a 6.75 s stage.

Not done, because the shared part reads the encoder's state through `inputs.vocab` and
`inputs.pred_fn` (`Refine_encode.known_predicate_fn`, `ctor_of_tester`: the registered
measures, the source constructors, the constant functions) and three flags
(`list_length_is_stdlib` and the two like it). Every pass registers those again from the same
module before `install`, so they should be equal at both calls, but nothing states or checks
that, and a pass that registered something from an earlier phase's result would make the
second pass read a stale answer about which functions are reflected.

To do it: make the shared part a value `install` keeps for the module (by identity, as
`pass_memo` does), list what it reads from the encoder, and compare under
`MARCH_REFLECT_ANALYZE_CHECK` (the comparison already exists for the two analyses of one
`install`; extend it to the second pass). The tables the shared part writes
(`fail_call_spans`, `fn_captures`, `Refine_term.capture_params`, `spec_params`) have no other
writer, so they can stay as the first pass left them.

Guard: `MARCH_REFLECT_ANALYZE_CHECK=1 scripts/oracle-base.sh refine`, group `refine-pass-memo`.
