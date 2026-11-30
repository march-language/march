# ocap phase 8c-1: written capture sets, checked where they are written (2026-11-30)

Plan: `specs/plans/2026-11-29-ocap-p8c-public-signatures-plan.md` (the user took all three
recommendations on 2026-11-29: unannotated public parameters stay inferred; dependency code
gets warnings for one release; two PRs, this one breaking nothing). Design:
`specs/2026-11-11-ocap-capture-checking-design.md` §4, §5, §7.2, §8.1, §11.

## What it does

- **Syntax.** A capture set in a type: `a -> b needs c` (binds to the nearest arrow),
  `(T needs S)`, `needs (c, IO.Console)`, `needs ()`. Allowed on a parameter's type, a declared
  type's field or constructor argument, and inside parentheses (so a result's own set is
  `: (T needs S)`). One element is bare, several parenthesised, so a set never runs into the
  commas around it. A function's clause takes capture variables (`needs c`, `needs (), c`);
  they ride in the attribute `needs_var:<name>` and set no run-time limit (design §4.3). AST:
  `TyNeeds of ty * needs_elem list`. The HM typechecker reads through it; the formatter prints
  every form back; the tree-sitter grammar follows (`captured_type`, `capture_set`).
- **Rule 3** (`capture_exceeds_signature`): a public function's written result set must cover
  the scopes the returned value reaches and name the variable of every parameter whose
  function the value runs.
- **Rule 2 at written scopes** (`capture_exceeds_param`): an argument for a public parameter,
  or a value put in a declared field, whose written set is scopes alone must stay inside them.
  A set with a variable accepts anything.
- **Handle borrow, §7.2** (`capture_borrow_escape`, a warning in 8c-1): a public function's
  handle parameter may not be stored, sent, kept by a builtin, or returned inside a written
  result type that does not name it (`(Reader needs h)`).
- **Misplaced sets** (`capture_set_misplaced`): a set on a private function, a `let`
  annotation or a lambda's parameter is an error, since those sets are inferred.

## How it is built

The 8a pass (`lib/typecheck/capture.ml`) still infers every function, public ones included;
callers keep using the inferred scheme. A written set is an upper bound checked after solving:
`bound` records for rule 2 (call sites and constructor/record fields), and per public function
(`s.sigs`, from `scan_decls`) a walk that pairs the written parameter types with the scheme's
set variables (`written_positions`) for rule 3, and a reachability check from each handle
parameter's variable to the sinks and the result for the borrow rule. Findings come back as
`result.signature_findings` and `check_capture_escapes` reports them. The pass now also runs
when a program writes a set or has a public function with a handle parameter.

## Rulings

- Callers use the inferred scheme, not the written one, in 8c-1. The checks make the inferred
  one at most the written one wherever a set is written; 8c-2 switches callers to written
  schemes along with "a bare arrow captures nothing".
- The borrow rule's result path applies only when the result type is written (an unwritten
  one is inferred, as an unannotated parameter is under Q1). Its store path always applies.
  It is a warning here, so that nothing that compiled before is rejected; 8c-2 makes it an
  error.
- Several elements need parentheses (`needs (p, q)`), where the design wrote `needs p, q`: in a
  parameter list or a tuple type the bare form is ambiguous.
- Fixed in passing: the pass skipped an entry-module function whose bare name matched a prelude
  function (`compose`), because entry-module keys are bare and the stdlib check went by key. It
  now goes by where the body is (`user_body`).

## Not in 8c-1

- A bare arrow meaning "captures nothing", rule 4 (`needs c` on a function that calls `f`), the
  stdlib migration, the dependency-warning rule, interface methods' written sets, and machine
  fixes for `forge fix`: 8c-2.
- A set written in a type alias is not reported (the alias form does not parse a parenthesised
  arrow type).
