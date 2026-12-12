# DONE 2026-12-12: a statement-position match leaked an owned parameter on its reading arms

Found by triaging `Session.ip_step`, one of the seven verifier findings in distributed stdlib
(`2026-10-12-distributed-stdlib-leaks-from-verifier-sweep.md`).

## Shape

```march
pfn step2(s : S) : Bool do
  match s.n > 0 do
    true -> s.trace("y")      -- only reads s
    false -> cancel(s, 2)     -- hands s over (an owned parameter)
  end
  true                        -- the match is a statement
end
```

The reading arm never released `s`. Compiled, 1000 calls with a fresh record each left about
3000 objects (the record and its two closures). The same match as the function's value was
fine. `ip_step`'s crash branch has this shape: `Some(h) -> ip_forget(st, ep); st.trace(..);
h(..)` against `None -> ip_cancel(st, ..)`, followed by `true`.

## Cause

Perceus's parameter-drop pass (`push_path` in `Perceus.insert_owned_aggregate_param_drops`)
walks to each path's end and releases the owned candidates the path still holds. For
`ELet (v, e1, e2)` it already handled a candidate that `e1` takes on some paths: it pushes the
drop into `e1`, whose paths each know what they took (the `keeps_new` fix of 2026-10-12). The
`ESeq (e1, e2)` case only forwarded `not_taken_in e1 live` to `e2`, so a candidate taken on
any path of `e1` was dropped on none.

## Fix

`ESeq` now mirrors `ELet`: the candidates that `e1` takes somewhere and `e2` never names are
pushed into `e1`. `e1`'s value is discarded, so a tail that still reads a candidate is rebound
at an erased `$discarded` type, and the tail-projection dup is skipped for it (a dup of a
discarded value would leak).

## Tests

- `test/native/seq_case_param_drop_leak_probe.march`: both shapes over fresh records (main:
  `LEAK 6000`; now none), and a shared record the caller keeps reading (the use-after-free
  witness). Clean under `MARCH_SANITIZE=1`.
- `test_codegen` `tir_verify` "rc: statement-position match releases the param": the verifier
  with leaks on finds nothing in `step` / `step2`. Red with the `perceus.ml` change reverted.
