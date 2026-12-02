# ocap phase 8c: public signatures (plan)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** a public function's signature says what the function values it takes, returns and calls
may do. A bare arrow in a public signature means "captures nothing", and the compiler checks
rules 2–4 of design §8.1 plus the handle-borrow rule of §7.2. The stdlib migrates in the same
change, and `forge fix` applies the fixes.

**Architecture:** the capture sets that 8a infers (`lib/typecheck/capture.ml`) gain a second source.
For a public function, the scheme comes from its written signature instead of its body, and the
body is checked against that scheme. Callers use the written scheme. Private functions, lets and
lambdas stay inferred. The HM typechecker does not see sets: desugar strips them out of types into
attributes, as 8b did for `scoped`.

**Tech stack:** OCaml compiler (menhir parser, typechecker, capture pass), March stdlib, forge.

**Spec:** `specs/2026-11-11-ocap-capture-checking-design.md` (§4.1–4.3, §5, §7.2, §8, §9.4,
§11.1, §11.3, §11.4, §15, §16). Parent: `specs/2026-11-10-object-capability-design.md` §13, §17.

## Global constraints

- A bare arrow in a public `fn` signature or an interface method signature captures nothing. A bare
  arrow in a type declaration's field captures the enclosing value's set (§4.2, unchanged from 8a).
- A clause with only capture variables sets no run-time limit (§4.3). No migration adds a concrete
  scope to a clause.
- `needs` binds to the nearest arrow. A result's own set needs parentheses: `: (Client needs S)`.
- No run-time change: the IR oracle must stay identical apart from the migrated stdlib's own line
  numbers.
- Typecheck time over the stdlib and `bench/` must stay within 5% of the base (§18).
- Every new diagnostic gets a slug, an `--explain` page, a golden `test/errors/` case with its
  `.json` form, and a machine fix where one obvious edit exists, so `forge fix` applies it.
- REPL and test modules are private: everything there is inferred (§5).
- Stdlib: `List`, `Map`, `Seq`, `Enum`, `Option`, `Result`, `Task`, `HttpServer` handlers,
  `Check`, and every interface with a function-typed method migrate in the same change.

## Open choices (answered 2026-11-29: the user took all three recommendations)

1. **A public function's unannotated parameter** (`fn async(f) do`, `fn map(seq, f) do`: most of
   `Seq`, `Task`, and many user modules). *Recommended:* inferred, like a private function's;
   rules 2–4 apply only to written types. Today's untyped public code keeps compiling. The
   migration annotates the stdlib modules the design names, so those callers get the written
   rule. *Alternative:* an unannotated parameter of a public function counts as a bare arrow
   (captures nothing). That would reject most existing libraries until they are annotated.
2. **Code outside the package being built** (`MARCH_LIB_PATH` and forge dependencies).
   *Recommended:* rules 2–4 are errors in the stdlib and the entry package, and warnings (same
   message and fix) in dependency code for one release. A dependency's author can run `forge fix`;
   its user cannot edit it. *Alternative:* errors everywhere, as the design says.
   *Superseded 2026-12-02, before any release shipped 8c-2:* errors everywhere. The
   warning-only path for dependency code (Task C) is removed;
   `specs/progress/2026-12-02-ocap-p8c2-dependency-errors.md`.
3. **One PR or two.** *Recommended:* two.
   - **8c-1, nothing that compiles today stops compiling:** sets in surface types (`a -> b needs
     c`, `(T needs S)`); a written set is checked where it is written (rule 3 for a written result
     set, rule 2 against a written explicit set); the handle-borrow rule with `(T needs h)`.
   - **8c-2, the breaking change:** bare means "captures nothing" (rule 2 at bare parameters),
     rule 4, the stdlib migration, `### Changed`.

   Each is reviewable at about half the size, and 8c-1 can land and be used before the migration
   is done. *Alternative:* one PR, as the design's table has it.

The tasks below are written for the recommended answers. A different answer changes Task 3's scope
(Q1), Task 4's severity rule (Q2), and where the PR boundary falls (Q3); nothing else.

## Review focus

1. A public function that forwards its parameter to another public function: the forwarding must
   type (`fn each(xs, f : a -> b needs c) needs c do List.map(xs, f) ... end`).
2. An interface method with a function-typed parameter: impls checked against the method's set,
   and a generic caller of the method needing no variable for it (§9.4).
3. A public function returning a closure that captures a parameter's set (`compose`): the result
   set written as variables is accepted.
4. Partial application and pipes into a migrated stdlib function keep checking.
5. A dependency compiled ungranted and granted gives the same signature verdicts (§14).

---

### Task 1: sets in surface types

**Files:** `lib/ast/ast.ml` (`TyNeeds of ty * cap_set_entry list`), `lib/parser/parser.mly`,
`lib/parser/token_filter.ml` if `needs` inside a type conflicts with the clause,
`lib/desugar/desugar.ml` (strip from fn signatures into attributes, as `scoped_param` is), every
exhaustive `Ast.ty` match (the 8b sweep list), `tree-sitter-march/grammar.js`,
`specs/lang/surface-syntax.md`, `specs/lang/grammar.md`.

- Parse `a -> b needs S` (binds to the nearest arrow) and `(T needs S)` in parameter and result
  types. `S` holds scopes, capture variables (lowercase), parameter names and `()`. The trailing
  header `needs` stays the clause.
- Tests (`test/test_captures.ml`, group `signature syntax`): each form parses and round-trips
  through the formatter; `fn f(g : a -> b needs c) : R needs c do` keeps the clause; a set written
  anywhere else (a let annotation, a type alias) is an error with a slug.
- Red: each parse test fails on main.

### Task 2: written schemes in the capture pass

**Files:** `lib/typecheck/capture.ml`, `lib/typecheck/capture_ty.ml`.

- A public function with a written signature gets its scheme from the signature: a bare arrow is
  the empty set, `needs c` a variable shared across the signature, `needs S` a constant, a
  parameter name that parameter's set, `needs h` a handle parameter's tracked name.
- Callers instantiate the written scheme. The body is walked against it (Tasks 3–4).
- Tests: `--dump-captures` prints the written scheme for a public function and the inferred one
  for a `pfn`.

### Task 3: rules 2 and 3, and the handle-borrow rule (8c-1 errors)

- **Rule 2 at a written explicit set:** a closure passed to `f : a -> b needs IO.Console` must be
  covered by `IO.Console` (`capture_into_pure` / `capture_exceeds_param`; wording per §11.1).
- **Rule 3:** a public function's returned value must be covered by its written result set
  (`capture_exceeds_signature`, §11.3, with the unparenthesised-result variant).
- **Handle borrow (§7.2):** a public function's handle parameter not named in its result type may
  not reach the result, a table, a message or a spawned actor. Each handle parameter gets a tracked
  name checked at the definition, reusing 8b's `sink` and `find_escapes`.
  `fn new(h : File.Handle) : (BufReader needs h)` lets it escape to the result.
- Tests: one reject and one accept per rule; the design's `BufReader.new` case; a borrowing public
  function that stores its handle, rejected at its definition; golden `test/errors/` cases.

### Task 4: bare means "captures nothing", and rule 4 (8c-2)

- **Rule 2 at a bare written parameter:** a capturing closure into `f : a -> b` of a public
  function is rejected, with the §11.1 help text and a machine fix that adds `needs c` to the
  parameter and to the clause.
- **Rule 4:** a public function that calls a value whose set holds a variable or tracked name must
  list it in its clause (`capture_unlisted_call`, §11.4, machine fix).
- **Severity:** an error, except in code outside the package being built, where it is a warning
  (Q2).
- Tests: reject, accept, and `forge fix` applying the fix (run `--check-json`, apply, check clean),
  for each rule.

### Task 5: stdlib migration (8c-2)

- Annotate and add `needs c` to every public higher-order function in the modules §15 names, and
  to every interface method with a function-typed parameter. Make `Task.async`'s result carry the
  callback's set (§9.2).
- Done when `scripts/run-tests.sh` is green, the capture oracle and stdlib sweep are green, and a
  `--check` of every `examples/` and `bench/` program has no new diagnostic.

### Task 6: records

- `specs/lang/capabilities.md` (regenerate `docs/`), `--explain` pages, CHANGELOG (`### Added` for
  8c-1, `### Changed` for 8c-2), progress files, and closing the umbrella todo and
  `2026-11-25-ocap-p8c-handle-borrow-rule.md`.
- Checks for each PR: the full suite; `scripts/oracle-base.sh all`; `scripts/capture-cost.sh`;
  binary size of the bench programs, base vs branch; a fresh whole-branch review; a draft PR with
  the results in its body.

---

## 8c-2: the breaking half (planned 2026-12-01, after 8c-1 merged as #1368)

8c-1 checks a written set where it is written. 8c-2 makes a public signature's *bare* positions
mean "captures nothing", adds rule 4, gives each finding a machine fix, and migrates the stdlib
so that what compiled before still compiles.

**Survey.** About 245 public stdlib functions write an arrow in a parameter or result type
(`Enum` 23, `List` 21, `OrderedMap` 17, `SortedSet` 15, the cluster modules, …). No stdlib
interface has a function-typed method, and across the repo two interface methods do. Forge
gives every dependency its own root with a `forge.toml` (path deps, and git or registry
deps under `~/.march/cas/deps/`).

### Rulings for 8c-2

- **What "bare" covers.** In a public `fn`'s *written* parameter and result types, an arrow
  or a data type that holds function values (a `T.Con` with its own set), written without
  `needs`, is the set `()`. Type variables stay parametric. Unwritten parameters and results
  stay inferred (Q1). A field in a type declaration keeps 8a's meaning (the enclosing value's
  set).
- **Callers keep the inferred scheme.** The checks now bound it by the written one at every
  public position (bare included), so callers can only see less than the signature says.
  Cost if wrong: a body change that stays inside its signature can still change a caller's
  verdict. The full "callers see the written scheme" switch is a follow-up todo.
- **Dependency code** is a file whose nearest `forge.toml` differs from the entry file's
  (Q2). There, rules 2–4 are warnings with the same message and fix. The stdlib is always
  checked as errors, by a test over the whole stdlib (`MARCH_CAPTURES=all`).
- **Machine fixes** insert text at zero-width spans found in the source, because `Ast.ty`
  has no spans: the end of a parameter's type (the next `,` or `)` at depth 0 after the
  parameter's name), and the point before ` do` for a clause. Variables are named `c`,
  then `c2`, `c3`, …, skipping names already used in the signature. A fix that cannot find
  its place is `Has_placeholders` (shown, not applied).
- **Interface methods** take written sets like a public `fn` (no longer
  `capture_set_misplaced`); an impl's result is checked against the method's written result
  (rule 3). Nothing in the stdlib uses it.

### Task A: bare means "captures nothing" (rules 2 and 3)

**Files:** `lib/typecheck/capture.ml` (`scope_bounds`, rule 3), `lib/typecheck/typecheck.ml`,
`lib/errors/code.ml`, `test/test_captures.ml` (group `bare signatures`), `test/errors/`.

- Rule 2 at a bare parameter: `capture_into_pure` (§11.1). Message names the callee and
  parameter, what the argument captures and why, and prints the callee's declaration. Fix
  (in the callee's file): add `needs c` to the parameter's type, and to the callee's clause
  when the callee calls it.
- Rule 3 at a bare result: `capture_exceeds_signature`, the unparenthesised variant of §11.3.
  Fix: write the result as `(T needs S)`, where S is the inferred set with parameter
  variables by name.
- Tests: reject and accept for each; a bare data-type parameter (`c : Client`); a type
  variable parameter stays parametric; an unannotated parameter stays inferred; the fix
  applied by `forge fix` leaves a program that checks clean. Red: each fails with the rule
  switched off.

### Task B: rule 4, `capture_unlisted_call` (§11.4)

- A public function whose written parameter carries a capture variable (or is named in a
  set) and whose body runs it (the variable reaches the scheme's `sc_val`) must list the
  variable in its clause. One diagnostic per function, naming every missing variable; fix
  adds them to the clause (`needs c` before ` do`, or `, c` after an existing clause).
- Tests: reject, accept, forwarding (`List.map(xs, f)` in a function with `f : … needs c`),
  partial application and pipes, `forge fix` round trip.

### Task C: dependency code warns

*Superseded 2026-12-02: dependency code errors like the entry package's (Q2 above). The
predicate and the warning path below were removed before 8c-2 shipped.*

- `Typecheck_builtins.file_is_dependency` (nearest `forge.toml` differs from the entry's;
  the entry is set by the driver). Rules 2–4 become warnings there.
- Test: a two-package fixture (`test/captures/dep/…`) gives warnings in the dependency and
  errors in the entry; the stdlib test gives errors.

### Task D: stdlib migration

- A script (`scripts/capture-migrate.py`, kept for user projects too) adds a fresh variable to
  every bare arrow in a public stdlib signature's parameter types, then runs `--check-json`
  over the stdlib and applies rule-3/rule-4 fixes until none remain. Nested arrows that the
  script cannot place are done by hand.
- `Task.async` carries its callback's set in its result (§9.2).
- Done when the stdlib test is clean, `scripts/run-tests.sh` is green, and a sweep of
  `examples/`, `bench/`, `specs/lang/` and test fixtures has no new error (or each is migrated
  in the same change).

### Task E: records and checks

Same as Task 6: explain pages for the new slugs, `specs/lang/capabilities.md`,
`### Changed` in the CHANGELOG, progress file, close the umbrella todo; the full suite,
`scripts/oracle-base.sh all` (IR changes only where stdlib line numbers move), capture cost,
binary size, a fresh whole-branch review, and a draft PR.
