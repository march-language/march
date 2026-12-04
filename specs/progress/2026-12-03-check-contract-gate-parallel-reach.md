# The check's contract pass no longer runs for every program that uses depot (2026-12-03)

Phase 0, item 1 of `specs/plans/incremental-compiler-plan.md`.

## Symptom

`march check` and `march --check` ran `Contract_pipeline.check_contracts`, a
full lowering plus the whole post-lower TIR pipeline, whenever the program had
an allocation obligation **or** `Portable.declares_resource m` held, where `m`
is the whole program (stdlib and dependencies included). depot declares
`resource Db` / `resource Stmt`, so every app depending on depot paid for an
extra lowering on every check: ~4.9 s of forgepm's ~21 s check, though forgepm
declares no contracts and runs nothing in parallel.

## What the pipeline can report without an obligation

`check_contracts` returns `pipe.contract_diags` =
`Portable.check` @ `Alloc_contract.check`, or, when lowering raises,
`unchecked_warnings`, which is empty without an obligation. So without an
obligation it can report exactly two things:

1. **A `portable_capture` violation** (`lib/tir/portable.ml`): a closure,
   allocated in some function F, is handed to a parallel slot (a parameter of a
   `seeds` combinator such as `List.pmap`, or a parameter or capture of a
   function that hands it on to one), and captures a value whose type reaches a
   native resource. It is reported at F's declaration (a lambda at the named
   function it sits in), and the callers keep only diagnostics in user files.
2. **A `Tagged(_, NoAlloc)` / `Realtime` policy violation**
   (`Alloc_contract.check`'s `policy_diags`).

## The narrower gate

`obligation || (declares_resource m && (declares_policy_type m || reaches_parallel))`

- `Contract_pipeline.declares_policy_type`: the program declares a type named
  `NoAlloc` or `Realtime` (any module depth). A policy-tagged parameter names
  one; the stdlib declares neither, so a program that can hit (2) declares it.
- `Portable.reaches_parallel ~program ~user`: take every function in the whole
  program whose body refers, by name and transitively, to a seed combinator;
  then ask whether any user declaration refers to one of those names. Names
  are matched on their last segment, ignoring qualifiers and local shadowing,
  which can only say yes more often than resolution would. The walk is
  `March_ast.Calls.exists_subexpr` (exhaustive over `Ast.expr`) under a new
  `Portable.decl_code`, exhaustive over `Ast.decl` with no catch-all.

Why it cannot miss a violation of kind (1): each hand-off to a parallel slot is
a call or a closure allocation in TIR, i.e. a by-name reference to the callee
in the source of the function that makes it (a lambda's body is part of the
enclosing function's body). A violation reported in a user file needs a user
function F making such a hand-off. If no user declaration refers to any
function that can reach a seed, F does not exist. Two details: `user_ast` is
exactly the declarations of the files the callers treat as user code (for
`march check`, every listed and import-resolved file, dependencies included;
for `--check`, the entry plus its resolved imports), and a violation whose
function has no declaration gets a dummy span, which the callers count as
user, but such a function is still lowered from some declaration, all of which
`decl_code` walks when that declaration is user code. Code the lowering
synthesises from nothing (dispatch loops, RPC stubs) never passes a closure to
a parallel combinator.

Why a *syntactic* gate on resource type **names** in user code (the obvious
first idea) is not enough: the user can hold a handle whose type is inferred
(`let a = Dep.fresh()`), never writing `Acc`, and today's check rejects
capturing it in `List.pmap`. The new test pins that.

## Result

`march check` on depot 0.4.0's `lib/` (main, warm, interleaved, 3 runs each):
9.2-11.0 s before, 2.8-4.4 s after, identical output.

## Tests

`test/test_portable.ml` (suite `run_compiler`, "portable_closures"):
- `check gate: dep resource, inferred type`: an app whose own code captures a
  library's resource (type inferred, never written) in `List.pmap` is still
  rejected by `march check` and `march --check`, same message.
- `check gate: dep resource, no parallel code`: a program using a
  resource-declaring library but running nothing in parallel is not lowered
  (`Contract_pipeline.check_lowerings`, a counter the gate increments).
- `check gate: parallel code is lowered` (direct `List.pmap`, a library
  wrapper found by the fixpoint, `List.pmap` as a value, a `NoAlloc` policy
  type) and `check gate: no resource, not lowered`.

`scripts/check-diag-oracle.sh` records `march check` / `march --check` output
over the repo's forge projects, `test/imports/`, `test/errors/` and depot
0.4.0's `lib/`; before/after recordings compare identical.
