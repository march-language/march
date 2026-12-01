# Refinement VC cache: a machine-wide tier for the stdlib's queries (2026-11-30)

Every project's VC cache (`<cwd>/.march/cas/vc`, `lib/refine/vc_cache.ml`) starts empty, so
the first check of every project, and every CI run, paid z3 for the same stdlib queries:
on hello world 565 queries, about 0.33 s of the refinement checker's 0.75 s in a fresh
directory. Since the per-function solver constants
(`2026-11-29-refine-function-local-counters.md`) a stdlib query's text is the same in every
run, so its verdict can be shared across projects.

## What changed

`Refine.discharge_raw` (`lib/refine/refine.ml`) has a second tier at
`$HOME/.march/cas/vc`: the same layout and the same keys (the key already holds z3's
identity, version, limits and platform). For a query from stdlib code:

- lookup: the project tier, then the machine-wide tier; a machine-wide hit is also written
  into the project tier (and a proof's unsat core beside it, when there is one);
- store: a fresh z3 answer is written to both tiers.

The existing rules are unchanged: `rejected` is never stored; `unknown` under the rlimit is
stored (as it always was in the project tier) and read back as `unknown`; nothing is stored
from a z3 without an identity; writes are atomic; a `.core` file sits beside its verdict.

A query from user code behaves exactly as before (project tier only), so one project's
verdicts and counterexamples never reach another's output.

## Where the origin comes from

The discharge does not know which code a VC came from, so the checker says so:

- `Refine.shared_files`: the files whose queries may use the tier. `Refine_check.check_module`
  sets it to `final_hidden ~audit skip_stdlib_bodies`, the same predicate under which the final
  walk leaves stdlib bodies out (the driver's `refine_skip_stdlib_bodies`: the stdlib's files,
  never the entry file; only on the plain check/compile path, and not under an audit or the
  termination report/inference switches). Every other caller (LSP, `march test`, the probes,
  the inference and report modes) leaves it `None`: no machine-wide tier.
- `Refine.with_origin files` / `with_stdlib_origin b` open the scope around the code being
  checked: the postcondition gate's `verdict` (`refine_post.ml`, per function, by the files of
  its name and clauses), the element-return gate's `proves` (`gate_elem_returns`), and the
  final walk's per-leaf `visit_decl` (`walk_final`, by `decl_hidden`). Anything else (the
  induction-hypothesis preparation, termination planning, a derived impl with its synthetic
  `<none>` span) runs with the scope closed and so stays project-only. A nested scope replaces
  the outer one, so a user definition checked from inside a stdlib scope is project-only too.

Measured on hello world (`--check`, private HOME, fresh cwd): 565 z3 queries with a cold
machine-wide tier, 13 with it warm (stdlib queries with no storable answer, asked in a warm
project tier too); 852 cache lookups either way.

## Counterexamples list their bindings in a fixed order

The identity run against 2622bdaae found 2 of 1,152 fixtures
(`specs/lang/refine/reject/s02_return_tail_inner_binder.march`,
`specs/lang/types/reject/t363_refine_return_tail_inner_binder_shadows_param.march`) whose
counterexample listed the same bindings in another order (`n(in) = 6` before or after
`n = -1`). z3 lists a model in an order that follows the shared solver's history, so the
same user query printed differently once the stdlib's queries were served from the cache
instead of asked. The base compiler already did this: the same fixture edited and rechecked
in a project whose VC cache holds the stdlib's verdicts printed the second order. Building
with `_build/default/stdlib/lemmas.verified` staged (the test build) changes it too.

`Refine_scope.visible_model`, which every rendering of a model goes through (`cx_block`,
`format_cx`, `Refine_call.example_of_model`, the `termination_unproved` note), now orders
the bindings by the model's constant name (byte order; each constant appears once): a
variable precedes its derived entries (`n` before `n$in`, shown `n(in)`), and a measure
sorts by its own name (`len$xs`, shown `len(xs)`, under `l`). The values are untouched, and
the raw model (the VC cache, the witness validator) keeps z3's order. No golden moved: no
`test/errors` case shows a model with more than one binding.

Test: `test_refinecheck` `counterexample-order` renders a five-binding model in all 120
orders through `cx_block` and `format_cx` and requires one text (red before the sort). An
end-to-end reproduction (the real compiler, cold and warm tiers; or z3 primed with other
queries in process) did not reorder under the test build, so the unit test is the pin.

## For users

- `~/.march/cas/vc/` now also holds the stdlib's verdicts, a few hundred small files per z3
  version (917 after hello world). Clear it with `rm -rf ~/.march/cas/vc`; the next compile
  refills it.
- `MARCH_VC_GLOBAL=0` turns the tier off (project tier only, as before).
- A private `HOME` (the oracles, `scripts/triage.sh`, the test suites) has its own, empty tier;
  when HOME is the project root the two tiers are one directory and nothing is written twice.

## Tests

`test_refinecheck`, group `vc-global-tier` (harness as `stdlib-body-skip`: `list.march` as a
sibling module, prelude unwrapped, a private HOME per case):

- a stdlib query answered in one project is served to a second, fresh project from the
  machine-wide tier: hits > 0, z3 asked fewer queries, asked + served equals the first run's
  count; `MARCH_VC_GLOBAL=0` asks z3 everything again;
- a user query (a refined return through the gate, refined calls through the walk) stores
  nothing machine-wide, and a second fresh project asks z3 every one again.

Red proofs: case 0 fails with the machine-wide lookup disabled (`global_root` always `None`);
case 1 fails with `with_origin` sharing every file, and again with `with_stdlib_origin`
sharing every leaf.
