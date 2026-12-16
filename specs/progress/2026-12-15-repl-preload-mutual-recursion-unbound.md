`[P3]` `march repl FILE`: mutually recursive functions in the file are unbound (2026-11-26)

Loading a file whose functions call each other leaves both unbound:

```march
mod MR do
  needs IO.Console
  fn ev(n : Int) : Bool do if n == 0 do true else od(n - 1) end end
  fn od(n : Int) : Bool do if n == 0 do false else ev(n - 1) end end
end
```

`march repl mr.march` prints "I cannot find `od`" and "I cannot find `ev`" while loading,
then `ev(10)` at the prompt is "I cannot find `ev`". A batch run of the same module is
fine. The preload apparently checks the declarations one at a time, so the first one's
call of the second has nothing to resolve to.

A related failure seen at the same time, not investigated: with `od` no longer calling
`ev` (`fn od(n) do if n == 0 do false else n > 100 end end`, defined first), loading
succeeds but `ev(10)` at the prompt fails with
`March_tir.Llvm_calls.Unknown_callee("`ev` (called from
`$clodrop$$Clo_$jp7__repl1_method_words$0_Authority_method_words`) ...")`. Both happen on
main without the A1.3 change (checked 2026-11-26 by reverting it).

Found because `test/cap_conformance/frame_mutual_tail.march` (A1.3) cannot run in the
conformance runner's REPL mode; it is in `repl_unsupported` with a pointer here. Remove
that entry when this is fixed.

## Fixed 2026-12-15

`march repl FILE` loads the file's declarations one at a time, retrying
until no more load (`load_in_dependency_order` in `lib/repl/repl.ml`).
Functions that call each other never load that way: each is checked alone,
so the other is `unbound_variable`.

Now, when a pass makes no progress, the loader calls a fallback once
(`preload_group_stalled_fns`). It puts the stuck functions into one module
named after the file's module, with the file's `needs` lines, loads it, and
then loads `import <Module>` so the functions answer unqualified too. The
import is also registered with the JIT (`Repl_jit.register_use`), so both
engines resolve the short names. Anything still stuck after that is
reported as before.

Tests: `test/test_jit.ml`, "REPL FILE: mutually recursive functions load"
(JIT and interpreter). Both fail on the old loader.

One visible difference stays: a capability refusal inside such a function
names the frame `FrameMutualTail.pong`, where a batch run (whose file
module is the entry) says `pong`. So `frame_mutual_tail` stays in
`repl_unsupported` in `test/run_cap_conformance.ml`, with that reason. The
values agree.
