# forge test --affected

Done 2026-12-27.

`forge test --affected` runs the tests whose result could differ from their
last passing run, and `--explain` prints why, one chain of uses per test.

## Where the facts come from

`march --compile --test --test-facts -o OUT` writes `OUT.testfacts`: the test
program as a graph (`lib/driver/test_facts.ml`, format at its top). It is read
from the TIR just before the optimiser, not from the `refs` of `march facts`.
In the source, `refs` misses module-level `let`s, types, and the impl a `==`
or a `to_string` picks. In the TIR each of those is a name some body mentions.
If a use were missing there, dead-code elimination would have removed the
function and the link would have failed.

Each definition has a hash of its own text (`Serialize`, with type-variable
ids and panic positions normalised). The report headers of `test`, `assert`
and `Check.all` hold line numbers and are left out, so moving code changes no
hash. Test functions are now named by module and display name
(`Tir_names.test_fn_name`), not by position: before, one new test renamed
every later one.

The facts are a sidecar of the artifact (`Cas.sidecar_suffixes`), so a cached
build restores them.

## The choice

`forge/march/affected.march`, eleven Datalog rules. Four reasons to run: a
definition the test reaches changed; no passing run on record; it reaches a
capability with inputs from outside; it shares `IO.Mut` or `IO.Registry` state
with a test that runs. An unknown capability counts as outside.

The runner takes the exact positions (`--only=FILE`; `--filter` is a
substring) and reports each verdict as the test ends (`--results=FILE`), so a
run that dies owes the tests it did not reach. The old record is replaced only
after a run, so an interrupted run hides nothing.

`Check.env_or_none` reads `MARCH_PROP_SEED` and `MARCH_SKIP_PROPERTIES`,
forge's own switches. That one read of the environment is not reported;
otherwise every property test would always run.

## Evidence

`forge/test/test_affected.ml` writes a project from a model (plain calls,
`let`s, closures, functions by name and in lists, `Eq` and `Show` impls used
directly and under a list), edits constants, and compares the failing tests
with the model's and with a full run. The tests that run must be exactly
those that reach an edit or have not passed. A second case covers files,
vaults, a test that ends the process, moved lines and an app `main`.

Six deliberate breaks each turn it red: calls to impls and specialised functions not followed,
functions used as values not followed, `main` counted as used by every test,
no `outside` rule, no `shared` rule, a failed test recorded as passed. The
first version of the model missed two of them, because the compiler had
already made those calls direct; the list-held shapes were added for that.

On 14 of the repository's own stdlib test files as one project (672 tests,
27,000 facts) the choice takes 0.4 s, and an edit to one test runs one test.

## Limits

- The build is not shorter; only the run is.
- Clock and randomness are not reasons to rerun.
- The facts come from the native build only, not from `--target js` or the
  interpreter.
