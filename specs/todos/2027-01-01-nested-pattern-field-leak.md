`[P2]` Compiled code leaked a list bound by a nested pattern in `CRDT.ORSet.remove` (2027-01-01)

Found by the leak check of the `ORSet` reshape (`specs/progress/2027-01-01-orset-merge-laws.md`).
A reference-counting bug in compiled code; the interpreter is not affected and the output is
right.

## What leaks

`ORSet.remove` as first reshaped:

```march
fn remove(s : T(a), elem : a, to_key : a -> String needs c) : T(a) needs c do
  match s do
  ORSet(m, dead) -> do
    let k = to_key(elem)
    match Map.raw_get(m, k, Map.str_cmp) do
    None -> s
    Some(Kept(_, ts)) -> ORSet(Map.raw_remove(m, k, Map.str_cmp), bury(ts, dead, Map.str_cmp))
    end
  end
  end
end
```

with `ptype Kept(a) = Kept(a, List(String))` and `bury` a loop that consumes its list. Every
removed key left its tag list and the tag strings live at exit. A run of 120 adds and 24
removes and a few merges: 259 objects live at exit, against 1 (a string from `println`) with
the code below. The history of one leaked cell, from `scripts/gc-trace-report.py`:

    LIVE .. ctor#1 (32 bytes)  allocated at CRDT.ORSet.live_go#20:march_alloc  final rc 1
        alloc    rc=1    CRDT.ORSet.live_go#20:march_alloc
        inc_ref  rc=2    CRDT.ORSet.remove$T_Int$Int$Fn_Int_String#11:march_incrc
        dec_ref  rc=1    CRDT.ORSet.bury#5:march_decrc_freed

`remove` takes a reference for `ts`, `bury` gives it back, and the reference the map's entry
held is never released: the entry is freed (it is not in the live list) without its list.

## What does not leak

The same function with the entry bound whole and the list read by a function:

```march
    Some(entry) -> ORSet(Map.raw_remove(m, k, Map.str_cmp), bury(entry_tags(entry), dead, Map.str_cmp))
```

which is what `stdlib/crdt.march` has now. To reproduce: put the nested pattern back, build
`march --rc-trace --compile` of a program that adds and removes, run with `MARCH_TRACE_GC=1`.

A small stand-alone program with the same pattern (`Some(Kept(_, ts))` on a `Map.get`, then
`Map.remove` and a loop over `ts`) did NOT leak, so the pattern alone is not enough; what else
`remove` has is the enclosing `match s do ORSet(m, dead)`, the other arm returning `s`, and a
constructor built from two calls that use `m` and `ts`.

## Status on the final tree: NOT reproduced (2027-01-01, later the same day)

Asked for a small reproducer, I put the nested pattern back into `remove` as it is at the end
of the work (one line changed, everything else the final `stdlib/crdt.march`) and ran, with
`--rc-trace --compile`, both the dev build and `--opt 2`:

- one add, one remove: 1 object live at exit with the nested pattern, 1 without;
- a merge, then a remove of a merged key: 1 and 1;
- the probe that showed 259 (120 adds, 24 removes, merges): 1 and 1.

(The one live object is allocated in `main` in every run, including programs with no set.) Two
stand-alone programs with the same shape and no `CRDT` in them (`Kept`, a two-field wrapper,
an outer `match`, one arm that returns the argument, a constructor built from two calls; one
over lists, one over `Map` with a generic element and a `to_key` closure) do not leak either.

So the leak needs something `remove` or its callees had when it was first reshaped and no
longer have. That version was never committed, and I cannot say which difference matters: the
trace above is the only evidence. What changed between then and the final code, besides the
pattern: the loops were given `cmp` as a parameter, and `remove` was split into `remove_at`.
Whoever picks this up should start from the trace (a reference taken in `remove` for a field
of a `Some(Kept(_, ts))` scrutinee that `raw_get` returned, released once by the consuming
loop, with the entry freed without its list), not from a program.

## A second, older leak in the same module

A probe of four small cases (one tag for two elements, one removed, then a self-merge; a remove
and a concurrent add merged both ways; two elements under one key merged both ways; an add of
a tombstoned tag) leaves one entry, its one-cell tag list and a key string live at exit, with
the standard library as it was BEFORE this work and as it is now (the entry is allocated in
`ORSet.add`). Not narrowed down to one of the four.
