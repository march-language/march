# `[P3]` Function arity is not part of the function type

**Filed** 2026-10-12, the residual of
`specs/progress/2026-10-12-two-arg-fn-accepted-as-curried.md`.

`fn add(a, b)` and `fn a -> fn b -> a + b` share the type `a -> b -> c`, and
no closure records its arity, so applying a function value with a different
argument count than it takes fails at runtime (an arity panic interpreted, a
SIGSEGV compiled). The `callback_arity_mismatch` check catches the common
case syntactically: a named fn or lambda passed straight to a known fn whose
body applies that parameter with another count. It does NOT see function
values that flow through records, lists, `Option`, or a higher-order builtin,
or a parameter that is only returned or stored.

A sound fix needs one of:

- arity in the type: a separate n-ary arrow (and surface syntax for one of
  the two meanings `a -> b -> c` has today: fold's `f(acc, x)` vs Map's
  `cmp(a)(b)`), threaded through typecheck, the builtin signatures, TIR
  `convert_ty`, refinements and the LSP; or
- an arity-adapting call path (closure arity word plus `caml_applyN`-style
  over/under-application), a closure ABI change that reaches HCR.

**Findings 2026-10-13.** After the alias / let-bound-lambda extension
(`specs/progress/2026-10-12-two-arg-fn-accepted-as-curried.md`), these still
`--check` clean and crash at runtime (arity panic interpreted, SIGSEGV
compiled): a fn returned by another fn (`pfn pick() do add end`, then
`ap2(pick(), 1, 2)`), and a fn taken out of a list (`[add]`, `Cons(f, _)`,
`f(1)`). Both need arity to flow through types or values; no syntactic
extension reaches them soundly.

## Decision (2026-11-23, owner)

Arity goes in the function type (the first option above: a separate n-ary arrow, with surface
syntax), not the call-adapting closure ABI. A design note comes first; it covers the typechecker,
builtin signatures, TIR `convert_ty`, refinements and the LSP.

Until it lands, one interim fix is worth its own PR: a compiled call through a function value
whose arity does not match traps with the interpreter's message instead of jumping through a
mismatched pointer.

## Re-checked 2026-12-16

Both shapes still `--check` clean, give `arity mismatch: expected 2 args, got 1` interpreted and
`fatal SIGSEGV` compiled (run on e591fe34f). Plan:
specs/plans/2026-12-16-large-unblocked-bugs-plan.md, section 1. Points for the design note: the TIR
is already n-ary (`Tir.TFn`), and `Lower_types.convert_ty` invents the arity by uncurrying, so the
TIR step removes heuristics. The interim trap can carry the arity in LLVM prefix data on the apply
fn, leaving the closure layout and the hot-reload ABI alone; it will not cover closures the C
runtime calls with a fixed count. The progress note's "663 builtin signatures" is now 742 `TArrow`
occurrences.

## Findings 2026-12-16 (the interim trap was looked at and not done)

The interim trap needs the callee's arity at the call, and today nothing at run time has it.
What was checked, so the next attempt does not repeat it:

- **The call site cannot tell from types which calls are at risk.** `emit_callptr_closure`
  (`lib/tir/llvm_emit_call.ml`) already calls a variable typed `TFn([a], TFn([b], R))` with two
  arguments ("defun flattens curried apply functions but keeps the original curried type on the
  variable"), so both a one-argument and a many-argument call can be wrong. A check has to be
  on every indirect call.
- **The closure header has no free word.** The pad word (offset 12) is taken on a closure: a
  closure that captured authority has tag `MARCH_CLOSURE_TAG` and its pad is the creation epoch
  (`march_clo_capture_epoch`, `runtime/march_runtime.c`), and for other cells the pad is a record
  shape id (positive) or a boxed-ADT type id (negative). An arity stamp there would cover only
  closures without a captured authority.
- **A new closure field is the "closure ABI change that reaches HCR"** the owner decided
  against.
- **A side table keyed by the apply function's address** (registered at start-up, like
  `march_clo_register_drops`) costs a hash lookup on every indirect call, `List.fold`'s callback
  included.
- **LLVM prefix data looks like the right mechanism**: `define ... prefix i64 <magic | arity>`
  on every closure apply function and `$clo_wrap` trampoline, and one load and compare of the
  eight bytes before the loaded function pointer at each indirect call, trapping through a cold
  `noreturn` runtime function that prints the interpreter's
  `arity mismatch: expected N args, got M`. A magic in the high bits keeps a C function used as
  a closure body (the runtime builds a few) from being misread. It leaves the closure layout
  alone. Open points that made it too much for a release-day change: it changes the IR of
  every function that is or calls a closure (so every hot-reload implementation hash, and the
  IR oracle goes red everywhere, by intent); WebAssembly function pointers are table indices,
  so the check must be off there; it was not measured on `bench/list_ops.march`; and it could
  not be tried on macOS arm64 from the Linux session that looked at it.
