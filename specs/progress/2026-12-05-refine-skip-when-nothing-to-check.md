# The refinement pass is skipped when a program gives it nothing to check

`Refine_check.check_module` cost ~0.65 s on every compile and every `--check`, even of a program
with no refinement at all: 0.12 s building the termination graph of the whole program, 0.21 s
reflecting every reflectable stdlib function, and ~0.05 s each for lemma gating, the parameter
tables, the induction-hypothesis walk and the final walk. Every phase works over the stdlib, and
only the final walk over the user's code reads what they produce. With a cold VC cache the
induction-hypothesis phase also asks z3 about stdlib postconditions, and the pass took ~1.5 s.
(Measured with temporary phase timers on a warm `--check` of `test/native/range_reduce.march`;
`specs/todos/2026-12-04-refine-check-fixed-cost-per-compile.md` has the earlier breakdown.)

## Change

- `Refine_check.nothing_to_check ~is_user decls` (in the `.mli`): the first reason the pass must
  run, or `None`. Syntactic and conservative. The pass must run when a user declaration has:
  - a refinement type anywhere (signature, `let`, lambda, alias, record or constructor field,
    actor state, extern, `sig`);
  - a proof, `assert` or refinement message;
  - a `cap` declaration or a proof capability;
  - an actor invariant or a handler `ensures`, or an interface law;
  - a function attribute other than the nine the pass never reads (`inert_fn_attributes`:
    `deprecated`, `needs_var`, `net_dest`, `no_alloc`, `no_warn_race`, `no_warn_recursion`,
    `scoped_param`, `stdlib_internal`, `vectorize`);
  - a mention, by bare name, of a stdlib function, impl or interface method, actor message, type,
    constructor or record field whose declaration carries a precondition (a refined parameter), a
    proof attribute or a law, or of an interface with a law or a refined method.
  A refined return alone does not count: at a call it is only an assumption, and a program with
  no obligation of its own has nothing to use it for.
- `check_module` decides it under the conditions of the stdlib-body skip (`final_hidden`: the
  driver passed `?skip_stdlib_bodies`, so no report, audit or debug switch reads the walk's
  output, z3 is healthy and pinned, no hot reload; and no audit, `--termination-report` or metric
  inference). When the answer is `None`, `check_module_pass` runs only its setup (module
  registration, which the division- and overflow-safety passes over a stdlib `cap no_panic`
  module read) and the unknown-attribute warning, then returns (`Nothing_to_check`).
- `MARCH_REFINE_SKIP=0` turns it off; `MARCH_REFINE_SKIP_DEBUG=1` prints the decision
  (`refine-skip: on` or `refine-skip: off (<reason>)`).
- `scripts/refine-skip-gate.sh`: the identity gate. Each program is checked with `--check`, fresh
  HOME and cwd per run, as is and with `MARCH_REFINE_SKIP=0`; exit code and output must be
  identical. `--self-test` forces the skip (`MARCH_REFINE_SKIP=force`) on a refinement reject and
  must report RED.
- CI: a `refine-skip-gate` job, three shards, where `refine-agreement-gate` says the checker or
  the z3 pin changed (pushes to main, PRs touching `lib/refine/` or `lib/refinecheck/`). The
  decision is syntactic, so it can only start to miss an obligation when the checker changes.

## Two bugs the gate and the self-test found during the work

- `if nothing_to_check then () else a; b; c` is `(if … else a); b; c` in OCaml: the first
  version skipped one statement. The self-test went green; the early return is now an exception.
- The stdlib scan filtered modules by the module's own span, which for some stdlib modules is not
  in the stdlib file, so `Udp`'s contracts were never collected and `bench/udp_flood.march` lost
  its `Udp.resolve` hint. Modules are now never classified themselves, only their declarations.

## Evidence (2026-12-05)

- Gate over 1,915 programs (`test/native` and its multi-file fixtures, `test/snapshots/src`,
  `bench`, `test/cap_conformance`, `test/stdlib`, `test/refine/reflect`, `test/session`,
  `specs/lang/refine/reject`, `specs/lang/golden`, `specs/lang/types/{accept,reject}`,
  `test/errors`): 1,915 identical, skip engaged on 1,066 (`test/native` 274 of 463,
  `test/errors` 325 of 515). Self-test RED.
- Timing, warm `--check`, refinement stage / whole run: `range_reduce` 0.66 s → 0.04 s /
  1.65 s → 0.98 s; `ffi_codec` 0.73 s → 0.03 s / 3.66 s → 2.68 s. Cold VC cache: ~1.5 s → 0.03 s.
- `test_refinecheck` group `refine-whole-skip` (10 cases): an ordinary program is skipped, each
  kind of contract keeps the pass on, skipping changes no diagnostic.
- `refine-oracle` is unaffected by construction: it runs `--refine-report`, which keeps the pass on.

## Not done

- Name matching is by bare name, so `size` in a program matches any contracted stdlib `size`.
  Resolving qualified names (`List.size`) against the stdlib module would raise the engaged
  share; aliases (`alias List, as: L`) make it subtle.
- `march test` (`run_test_cmd`) does not pass `?skip_stdlib_bodies`, so it gets neither skip.
